defmodule DistributedTaskQueue do
  @moduledoc false

  alias DistributedTaskQueue.{QueueManager, WorkerSupervisor}
  alias DistributedTaskQueue.Repo
  alias DistributedTaskQueue.{CronJob, CronScheduler, Job, Queue, QueueCache}
  import Ecto.Query
  require Logger

  @doc """
  Enqueue a job and make sure its queue's manager will pick it up now.

  Every enqueue path — API, console, cron — goes through here, so this is the
  one place that wakes the queue. Called inside a caller's own transaction, the
  wake would run before the insert is visible; the job is then picked up on the
  manager's next poll instead.
  """
  def add_job(queue_name, job_attrs) do
    changeset = Job.changeset(%Job{}, Map.merge(job_attrs, %{"queue_name" => queue_name}))

    # A job in a queue with no row is never claimed, so refuse it up front
    # rather than accept work that would sit `pending` forever.
    changeset =
      if is_binary(queue_name) and get_queue(queue_name) != nil,
        do: changeset,
        else: Ecto.Changeset.add_error(changeset, :queue_name, "does not exist")

    result = Repo.insert(changeset)

    case result do
      {:ok, job} -> ensure_queue_running(job.queue_name)
      _ -> :ok
    end

    result
  end

  def add_queue(attrs) when is_map(attrs) do
    result =
      %Queue{}
      |> Queue.changeset(attrs)
      |> Repo.insert()

    case result do
      {:ok, queue} -> QueueCache.put(queue)
      _ -> :ok
    end

    result
  end

  def add_queue(queue_name) when is_binary(queue_name) do
    add_queue(%{"name" => queue_name})
  end

  def get_job(job_id) do
    Repo.one(from j in Job, where: j.id == ^job_id and is_nil(j.deleted_at))
  end

  def list_queues, do: Repo.all(Queue)

  def list_dead_letter_jobs do
    Repo.all(from j in Job, where: j.dead_letter == true, order_by: [desc: j.discarded_at])
  end

  @doc """
  Put a dead-lettered job back to run from scratch. Same reset as `retry_job/1`,
  limited to dead-lettered jobs.
  """
  def requeue_dead_letter_job(job_id) do
    case Repo.get(Job, job_id) do
      nil -> {:error, :not_found}
      %Job{dead_letter: true} -> retry_job(job_id)
      _ -> {:error, :not_dead_letter}
    end
  end

  @doc "Requeue every dead-lettered job in one statement. Returns `{:ok, count}`."
  def requeue_all_dead_letter_jobs do
    {count, queues} =
      Repo.update_all(
        from(j in Job, where: j.dead_letter == true and j.status == "discarded", select: j.queue_name),
        set: reset_fields()
      )

    queues |> Enum.uniq() |> Enum.each(&ensure_queue_running/1)
    {:ok, count}
  end

  @retry_from ~w(pending retryable completed discarded cancelled)
  @stop_from ~w(pending retryable)

  @doc """
  Run a job again from scratch: attempts reset, error cleared, due now.

  Works on any job that is not running — a finished one (completed, discarded
  or stopped) runs again, and a waiting one (scheduled or backing off) runs now
  instead of later. Returns `{:ok, job}`, or `{:error, :job_running |
  :not_retryable | :not_found}`.
  """
  def retry_job(job_id) do
    # Conditional, so a job claimed between the caller's look and this update is
    # left alone rather than flipped back to pending under a running worker.
    result =
      Repo.update_all(
        from(j in Job, where: j.id == ^job_id and j.status in ^@retry_from, select: j),
        set: reset_fields()
      )

    case result do
      {1, [job]} ->
        ensure_queue_running(job.queue_name)
        {:ok, job}

      _ ->
        case Repo.get(Job, job_id) do
          nil -> {:error, :not_found}
          %Job{status: "started"} -> {:error, :job_running}
          _ -> {:error, :not_retryable}
        end
    end
  end

  # Everything a job needs cleared to run again from scratch, due now.
  defp reset_fields do
    [
      status: "pending",
      dead_letter: false,
      attempts: 0,
      worker_id: nil,
      attempted_by: nil,
      error_message: nil,
      scheduled_at: nil,
      next_retry_at: nil,
      started_at: nil,
      completed_at: nil,
      discarded_at: nil,
      updated_at: DateTime.utc_now() |> DateTime.truncate(:second)
    ]
  end

  @doc """
  Stop a job so it does not run, or does not keep running.

  A waiting job (pending, scheduled or backing off) simply never runs. A
  running one has its worker process killed, on whichever node runs it, before
  it is marked stopped. Either way it ends with status `"cancelled"` and can be
  brought back with `retry_job/1`.

  Returns `{:ok, job}`, or `{:error, :already_finished | :not_found}`.
  """
  def cancel_job(job_id) do
    case Repo.get(Job, job_id) do
      nil ->
        {:error, :not_found}

      %Job{status: status} = job when status in @stop_from ->
        case mark_cancelled(job.id, @stop_from) do
          # Claimed since we looked: go round again and stop it as a running job.
          {:error, :changed} -> cancel_job(job_id)
          ok -> ok
        end

      %Job{status: "started"} = job ->
        kill_running(job)

        # Only if it is still marked running: a worker that finished just before
        # the kill keeps its real result.
        case mark_cancelled(job.id, ["started"]) do
          {:error, :changed} -> {:error, :already_finished}
          ok -> ok
        end

      _ ->
        {:error, :already_finished}
    end
  end

  @bulk_actions %{
    "retry" => :retry_job,
    "stop" => :cancel_job,
    "delete" => :delete_job,
    "requeue" => :requeue_dead_letter_job
  }
  @max_bulk 1_000

  def bulk_actions, do: Map.keys(@bulk_actions)
  def max_bulk, do: @max_bulk

  @doc """
  Apply `"retry"`, `"stop"`, `"delete"` or `"requeue"` (dead-letter only) to
  each job in `ids`.

  Each job gets exactly what the single-job function would do, so the rules
  stay in one place: a job the action does not apply to (retrying a running
  job, stopping a finished one) is reported rather than failing the batch.

  Returns `{:ok, %{succeeded: [id], failed: [{id, reason}]}}`, in `ids` order,
  or `{:error, :unknown_action | :too_many}`.
  """
  def bulk_job_action(action, ids) when is_list(ids) do
    cond do
      not Map.has_key?(@bulk_actions, action) ->
        {:error, :unknown_action}

      length(ids) > @max_bulk ->
        {:error, :too_many}

      true ->
        {:ok, run_bulk(Map.fetch!(@bulk_actions, action), Enum.uniq(ids))}
    end
  end

  defp run_bulk(fun, ids) do
    {succeeded, failed} =
      Enum.reduce(ids, {[], []}, fn id, {ok, errors} ->
        case apply(__MODULE__, fun, [id]) do
          {:ok, _job} -> {[id | ok], errors}
          {:error, reason} -> {ok, [{id, reason} | errors]}
        end
      end)

    %{succeeded: Enum.reverse(succeeded), failed: Enum.reverse(failed)}
  end

  defp mark_cancelled(job_id, from_statuses) do
    result =
      Repo.update_all(
        from(j in Job, where: j.id == ^job_id and j.status in ^from_statuses, select: j),
        set: [
          status: "cancelled",
          worker_id: nil,
          next_retry_at: nil,
          updated_at: DateTime.utc_now() |> DateTime.truncate(:second)
        ]
      )

    case result do
      {1, [job]} -> {:ok, job}
      _ -> {:error, :changed}
    end
  end

  # attempted_by is "<node>:<queue>". The manager running the job lives on that
  # node, so ask it there; if the node is gone there is nothing left to kill.
  defp kill_running(%Job{attempted_by: attempted_by} = job) when is_binary(attempted_by) do
    [node | _] = String.split(attempted_by, ":", parts: 2)

    if node == Atom.to_string(Node.self()) do
      QueueManager.cancel(job.queue_name, job.id)
    else
      :erpc.call(String.to_existing_atom(node), QueueManager, :cancel, [job.queue_name, job.id], 5_000)
    end
  rescue
    _ -> :not_running
  catch
    _, _ -> :not_running
  end

  defp kill_running(_job), do: :not_running

  @doc """
  Start the queue's manager, or wake it if it is already running, so a newly
  available job is claimed now.

  A `QueueManager` stops itself once its queue drains, and only
  `QueueBootstrapper` starts them at boot — so anything that makes a job
  claimable *after* boot (an enqueue, a requeue, a resume) has to call this or
  the job sits `pending` forever. A running manager is woken too: while it has
  jobs in flight it only re-polls when one finishes, so a free slot would
  otherwise sit idle behind a slow job.

  Idempotent, and safe to call as often as you like.

  If the queue row does not exist there is nothing to start, and any job already
  sitting in that queue is unclaimable — so this says so loudly rather than
  returning `:ok` on a queue that will never drain.
  """
  def ensure_queue_running(queue_name) do
    case get_queue(queue_name) do
      nil ->
        Logger.warning(
          "DistributedTaskQueue: queue #{inspect(queue_name)} has no queue row, so no worker " <>
            "was started. Jobs in it cannot be claimed until it is created."
        )

        {:error, :queue_not_found}

      queue ->
        start_or_wake(queue, 3)
    end
  end

  # A manager that has just found its queue empty is already stopping: it is
  # still registered, so start_queue reports :already_started, but it will never
  # handle a wake. wake/1 reports that, and we start a fresh one instead.
  defp start_or_wake(_queue, 0), do: :ok

  defp start_or_wake(queue, attempts) do
    case WorkerSupervisor.start_queue(queue.name, queue.max_concurrent_jobs) do
      {:error, {:already_started, pid}} ->
        case QueueManager.wake(pid) do
          :ok -> :ok
          :not_running -> start_or_wake(queue, attempts - 1)
        end

      _ ->
        :ok
    end
  end

  @default_page 100
  @max_page 1_000

  @doc """
  Jobs matching `"queue"` / `"status"`, oldest first, one page at a time:
  `"limit"` (default #{@default_page}, max #{@max_page}) and `"after_id"` (the
  last id of the previous page).
  """
  def list_jobs_filtered(filters \\ %{}) do
    query = from j in Job, where: is_nil(j.deleted_at)

    query =
      case Map.get(filters, "queue") || Map.get(filters, :queue) do
        nil -> query
        queue -> from j in query, where: j.queue_name == ^queue
      end

    query =
      case Map.get(filters, "status") || Map.get(filters, :status) do
        nil -> query
        status -> from j in query, where: j.status == ^status
      end

    query |> paginate(filters) |> Repo.all()
  end

  defp paginate(query, filters) do
    limit = (to_int(filters["limit"]) || @default_page) |> max(1) |> min(@max_page)
    query = from j in query, order_by: [asc: j.id], limit: ^limit

    case to_int(filters["after_id"]) do
      nil -> query
      after_id -> from j in query, where: j.id > ^after_id
    end
  end

  defp to_int(value) when is_integer(value), do: value

  defp to_int(value) when is_binary(value) do
    case Integer.parse(value) do
      {int, ""} -> int
      _ -> nil
    end
  end

  defp to_int(_), do: nil

  def list_jobs_in_queue(queue_name) do
    Repo.all(from j in Job, where: j.queue_name == ^queue_name)
  end

  def get_queue(queue_name), do: Repo.get_by(Queue, name: queue_name)

  @doc """
  Claim one available job for a worker, atomically across nodes.

  Select-then-update inside a transaction, rather than one
  `UPDATE ... WHERE id IN (SELECT ... LIMIT 1 FOR UPDATE SKIP LOCKED)`.

  The single-statement form looks tighter but is not safe here: Postgres may
  evaluate that subplan once per candidate row, and because `SKIP LOCKED` makes
  it depend on which rows are locked *at that instant*, successive evaluations
  return different ids. Several rows then satisfy `id IN (...)` and one statement
  marks them all `started` — the caller sees a multi-row result, reports
  `:no_jobs`, and those jobs are stranded in `started` with nobody running them.
  Reproduced: one claimer took two rows under a 5-way race.

  Holding the lock across two statements has none of that ambiguity:

    * `FOR UPDATE SKIP LOCKED` locks the row during the SELECT, so a concurrent
      claimer steps over it and takes the next one instead of blocking. This
      spreads N nodes across N rows rather than queueing them behind the oldest.
      Best-effort, not guaranteed — in a simultaneous burst a claimer can come
      back empty while work exists. That costs one poll cycle; the row stays
      `pending` and claimable.

    * The lock is held until commit, so no other transaction can touch the row
      between the SELECT and the UPDATE. That is what makes the update safe
      without re-stating the predicate.
  """
  def claim_job(queue_name, worker_id) do
    now = DateTime.utc_now()
    attempted_by = "#{Node.self()}:#{queue_name}"

    Repo.transaction(fn ->
      case queue_name |> claimable_job_query(now) |> unpaused(queue_name) |> Repo.one() do
        nil -> Repo.rollback(:no_jobs)
        id -> mark_claimed(id, worker_id, attempted_by, now)
      end
    end)
  end

  defp claimable_job_query(queue_name, now) do
    from j in Job,
      where:
        j.queue_name == ^queue_name and is_nil(j.worker_id) and
          ((j.status == "pending" and (is_nil(j.scheduled_at) or j.scheduled_at <= ^now)) or
             (j.status == "retryable" and
                (is_nil(j.next_retry_at) or j.next_retry_at <= ^now))),
      order_by: [asc: j.inserted_at],
      limit: 1,
      lock: "FOR UPDATE SKIP LOCKED",
      select: j.id
  end

  # Paused is read from the row, not this node's cache, so a pause made on
  # another node stops claims here too. A subquery rather than a join, so
  # FOR UPDATE locks only the job row, never the shared queue row.
  defp unpaused(query, queue_name) do
    paused = from q in Queue, where: q.name == ^queue_name and q.paused == true, select: 1
    from j in query, where: not exists(paused)
  end

  # The SELECT already locked this row, so the UPDATE does not need to re-state
  # the claim predicate. Anything other than a single updated row means the lock
  # did not hold, so treat it as "nothing claimed" rather than guessing.
  defp mark_claimed(id, worker_id, attempted_by, now) do
    result =
      Repo.update_all(
        from(j in Job, where: j.id == ^id, select: j),
        set: [
          worker_id: worker_id,
          status: "started",
          started_at: now,
          attempted_by: attempted_by
        ]
      )

    case result do
      {1, [job]} -> job
      _ -> Repo.rollback(:no_jobs)
    end
  end

  @doc """
  Record a worker's result, but only if `claimed` (the job as this worker
  claimed it) still owns the row.

  A run is identified by `attempted_by` + `started_at`, which a new claim or a
  retry always changes. Without this fence, a worker the reaper gave up on (or
  one whose node was cut off) could finish later and overwrite the result of
  the run that replaced it. A stopped job is left stopped. Returns `{:ok, job}`
  or `{:error, :stale | :not_found | changeset}`.
  """
  def settle_job(%Job{} = claimed, new_status, error_message \\ nil) do
    Repo.transaction(fn ->
      current = Repo.one(from j in Job, where: j.id == ^claimed.id, lock: "FOR UPDATE")

      cond do
        is_nil(current) -> Repo.rollback(:not_found)
        not same_run?(current, claimed) -> Repo.rollback(:stale)
        true -> current |> put_job_status(new_status, error_message) |> ok_or_rollback()
      end
    end)
  end

  defp same_run?(current, claimed) do
    current.status != "cancelled" and current.attempted_by == claimed.attempted_by and
      current.started_at == claimed.started_at
  end

  defp ok_or_rollback({:ok, value}), do: value
  defp ok_or_rollback({:error, reason}), do: Repo.rollback(reason)

  def update_job_status(job_id, new_status, error_message \\ nil) do
    job = Repo.get(Job, job_id)

    cond do
      is_nil(job) ->
        {:error, "Job not found"}

      # Stopped by hand. A worker that could not be killed (its node was
      # unreachable) must not overwrite that with its own result later.
      job.status == "cancelled" ->
        {:ok, job}

      true ->
        put_job_status(job, new_status, error_message)
    end
  end

  defp put_job_status(job, new_status, error_message) do
    extra =
      case new_status do
        "started" ->
          %{"started_at" => DateTime.utc_now()}

        "completed" ->
          %{"completed_at" => DateTime.utc_now()}

        "discarded" ->
          %{"discarded_at" => DateTime.utc_now(), "error_message" => error_message, "dead_letter" => true}

        "retryable" ->
          %{
            "error_message" => error_message || "Job failed",
            "attempts" => job.attempts + 1,
            "next_retry_at" => DateTime.add(DateTime.utc_now(), backoff_seconds(job.attempts), :second),
            "worker_id" => nil
          }

        _ ->
          %{}
      end

    job
    |> Job.changeset(Map.merge(extra, %{"status" => new_status}))
    |> Repo.update()
  end

  # Exponential backoff: 15 * 2^attempts, capped at 1 hour, plus up to 25%
  # random jitter so jobs that failed together (a receiver outage) do not all
  # retry at the same instant. attempts=0 → 15-18s, 1 → 30-37s, …, 8+ → 3600-4500s
  defp backoff_seconds(attempts) do
    base = min(15 * Integer.pow(2, attempts), 3_600)
    base + :rand.uniform(div(base, 4) + 1) - 1
  end

  # Returns milliseconds until the earliest waiting job in the queue becomes claimable —
  # a retryable job's next_retry_at or a pending job's scheduled_at — or nil if none
  # exist. Used by QueueManager to avoid shutting down while work is still coming due.
  def next_due_delay(queue_name) do
    now = DateTime.utc_now()

    next =
      Repo.one(
        from j in Job,
          where:
            j.queue_name == ^queue_name and is_nil(j.worker_id) and
              ((j.status == "retryable" and not is_nil(j.next_retry_at)) or
                 (j.status == "pending" and not is_nil(j.scheduled_at))),
          select:
            type(
              min(
                fragment(
                  "CASE WHEN ? = 'retryable' THEN ? ELSE ? END",
                  j.status,
                  j.next_retry_at,
                  j.scheduled_at
                )
              ),
              :utc_datetime
            )
      )

    case next do
      nil -> nil
      next_retry_at -> max(DateTime.diff(next_retry_at, now, :millisecond), 0)
    end
  end

  def delete_job(job_id) do
    job = Repo.get(Job, job_id)

    cond do
      is_nil(job) ->
        {:error, :not_found}

      job.status == "started" ->
        {:error, :job_running}

      true ->
        job
        |> Job.changeset(%{"deleted_at" => DateTime.utc_now(), "status" => "deleted"})
        |> Repo.update()
    end
  end

  def start_queue(queue_name) do
    case get_queue(queue_name) do
      nil -> {:error, :queue_not_found}
      queue -> WorkerSupervisor.start_queue(queue_name, queue.max_concurrent_jobs)
    end
  end

  def stop_queue(queue_name) do
    case get_queue(queue_name) do
      nil ->
        {:error, :queue_not_found}

      _queue ->
        pending_count =
          from(j in Job, where: j.queue_name == ^queue_name and j.status in ["pending", "retryable"])
          |> Repo.aggregate(:count)

        if pending_count > 0 do
          {:error, {:pending_jobs, pending_count}}
        else
          WorkerSupervisor.stop_queue(queue_name)
        end
    end
  end

  def delete_queue(queue_name) do
    case get_queue(queue_name) do
      nil ->
        {:error, :queue_not_found}

      queue ->
        # Stop the manager first so it cannot claim a job that is about to be deleted.
        WorkerSupervisor.stop_queue(queue_name)

        {:ok, disabled} =
          Repo.transaction(fn ->
            Repo.delete_all(from j in Job, where: j.queue_name == ^queue_name)

            # Cron jobs point at a queue by name, with no FK to cascade. Left
            # enabled they would keep enqueueing into a queue that no longer
            # exists, producing jobs nothing can ever run. Disable rather than
            # delete so the definition survives and can be repointed.
            {count, _} =
              Repo.update_all(
                from(c in CronJob, where: c.queue_name == ^queue_name and c.enabled == true),
                set: [
                  enabled: false,
                  updated_at: NaiveDateTime.utc_now() |> NaiveDateTime.truncate(:second)
                ]
              )

            Repo.delete!(queue)
            count
          end)

        if disabled > 0 do
          Logger.warning(
            "DistributedTaskQueue: disabled #{disabled} cron job(s) targeting deleted queue #{queue_name}"
          )
        end

        QueueCache.delete(queue_name)
        CronScheduler.reschedule()
        {:ok, queue}
    end
  end

  @doc """
  Update a queue's description or concurrency.

  A new `max_concurrent_jobs` is applied to the running manager straight away
  (see `QueueManager.resize/2`): raising it starts waiting jobs now, lowering it
  lets in-flight jobs finish rather than killing them. Only this node's manager
  is resized; managers on other nodes pick it up when they next start.
  """
  def update_queue(%Queue{} = queue, attrs) do
    result = queue |> Queue.update_changeset(attrs) |> Repo.update()

    case result do
      {:ok, updated} ->
        QueueCache.put(updated)
        QueueManager.resize(updated.name, updated.max_concurrent_jobs)

      _ ->
        :ok
    end

    result
  end

  def pause_queue(queue_name) do
    case get_queue(queue_name) do
      nil ->
        {:error, :queue_not_found}

      queue ->
        result = queue |> Queue.changeset(%{paused: true}) |> Repo.update()

        case result do
          {:ok, updated} -> QueueCache.put(updated)
          _ -> :ok
        end

        result
    end
  end

  def resume_queue(queue_name) do
    case get_queue(queue_name) do
      nil ->
        {:error, :queue_not_found}

      queue ->
        result = queue |> Queue.changeset(%{paused: false}) |> Repo.update()

        case result do
          {:ok, updated} ->
            QueueCache.put(updated)
            # A paused manager only re-checks every poll interval, and one that
            # never started (or idled out) would not check at all.
            ensure_queue_running(updated.name)

          _ ->
            :ok
        end

        result
    end
  end

  def create_cron_job(attrs) do
    %CronJob{}
    |> CronJob.changeset(attrs)
    |> put_next_run_at()
    |> Repo.insert()
    |> notify_scheduler()
  end

  def list_cron_jobs, do: Repo.all(CronJob)

  def get_cron_job(id), do: Repo.get(CronJob, id)

  def update_cron_job(cron_job, attrs) do
    cron_job
    |> CronJob.changeset(attrs)
    |> put_next_run_at_if_schedule_changed()
    |> Repo.update()
    |> notify_scheduler()
  end

  def delete_cron_job(cron_job), do: cron_job |> Repo.delete() |> notify_scheduler()

  @doc """
  Re-enable a cron job, restarting its schedule from now.

  `next_run_at` is always recomputed: a cron that was disabled for a week has a
  `next_run_at` far in the past, and leaving it there would fire an unintended
  catch-up run the moment it came back.
  """
  def enable_cron_job(cron_job) do
    cron_job
    |> CronJob.changeset(%{enabled: true})
    |> put_next_run_at()
    |> Repo.update()
    |> notify_scheduler()
  end

  def disable_cron_job(cron_job) do
    cron_job
    |> CronJob.changeset(%{enabled: false})
    |> Repo.update()
    |> notify_scheduler()
  end

  # The scheduler sleeps until the next known run, so any write that changes
  # when something is due has to wake it — otherwise a cron due in 10s can wait
  # for a run that is an hour out.
  defp notify_scheduler({:ok, _} = result) do
    CronScheduler.reschedule()
    result
  end

  defp notify_scheduler(result), do: result

  @config_replace_fields [
    :worker_module,
    :queue_name,
    :cron_expression,
    :interval_seconds,
    :timezone,
    :payload,
    :max_attempts,
    :overlap,
    :description,
    :updated_at
  ]

  def upsert_cron_jobs_from_config do
    Application.get_env(:distributed_task_queue, :cron_jobs, [])
    |> Enum.map(&upsert_cron_job_from_config/1)
  end

  defp upsert_cron_job_from_config(attrs) do
    changeset = CronJob.changeset(%CronJob{}, Map.put(attrs, :next_run_at, nil))

    if changeset.valid? do
      existing = Repo.get_by(CronJob, name: Ecto.Changeset.get_field(changeset, :name))

      # Clearing next_run_at on every boot pushes the schedule back each restart —
      # a service that redeploys hourly could keep deferring an hourly cron past
      # its slot forever. Only reset it when the schedule itself actually changed;
      # a nil next_run_at is recomputed by CronScheduler right after this runs.
      replace =
        if schedule_changed?(existing, changeset),
          do: [:next_run_at | @config_replace_fields],
          else: @config_replace_fields

      Repo.insert(changeset, on_conflict: {:replace, replace}, conflict_target: :name)
    else
      Logger.error(
        "DistributedTaskQueue: invalid cron_jobs config entry #{inspect(attrs)}: #{inspect(changeset.errors)}"
      )

      {:error, changeset}
    end
  end

  defp schedule_changed?(nil, _changeset), do: true

  defp schedule_changed?(existing, changeset) do
    Enum.any?([:cron_expression, :interval_seconds, :timezone], fn field ->
      Ecto.Changeset.get_field(changeset, field) != Map.fetch!(existing, field)
    end)
  end

  defp put_next_run_at(changeset) do
    if changeset.valid? do
      next_run_at = changeset |> Ecto.Changeset.apply_changes() |> CronJob.compute_next_run_at()
      Ecto.Changeset.put_change(changeset, :next_run_at, next_run_at)
    else
      changeset
    end
  end

  defp put_next_run_at_if_schedule_changed(changeset) do
    if Enum.any?([:cron_expression, :interval_seconds, :timezone], &Ecto.Changeset.changed?(changeset, &1)) do
      put_next_run_at(changeset)
    else
      changeset
    end
  end
end
