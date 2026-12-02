defmodule DistributedTaskQueue.HardeningTest do
  @moduledoc "Regression tests for the 2026-12-01 audit findings."
  use DistributedTaskQueue.DataCase, async: false

  alias DistributedTaskQueue.{CronJob, CronScheduler, Job, QueueCache, Reaper, Repo, Worker}

  defmodule OkWorker do
    @behaviour DistributedTaskQueue.Worker
    def perform(_payload), do: :ok
  end

  defmodule FailWorker do
    @behaviour DistributedTaskQueue.Worker
    def perform(_payload), do: {:error, "nope"}
  end

  defmodule ThrowWorker do
    @behaviour DistributedTaskQueue.Worker
    def perform(_payload), do: throw(:boom)
  end

  defmodule ExitWorker do
    @behaviour DistributedTaskQueue.Worker
    def perform(_payload), do: exit(:boom)
  end

  setup do
    QueueCache.all() |> Enum.each(&QueueCache.delete(&1.name))
    :ok
  end

  defp ago(seconds),
    do: DateTime.utc_now() |> DateTime.add(-seconds, :second) |> DateTime.truncate(:second)

  defp naive_ago(seconds),
    do:
      NaiveDateTime.utc_now()
      |> NaiveDateTime.add(-seconds, :second)
      |> NaiveDateTime.truncate(:second)

  describe "a worker's result is fenced to its own run (finding 1)" do
    test "a late result does not overwrite a newer run of the same job" do
      old_run =
        insert(:job,
          worker_module: inspect(OkWorker),
          status: "started",
          attempted_by: "a@host:q",
          started_at: ago(7_200)
        )

      # The reaper re-queued it and another node claimed it again.
      Repo.update_all(from(j in Job, where: j.id == ^old_run.id),
        set: [attempted_by: "b@host:q", started_at: ago(5)]
      )

      Worker.run_job(old_run)

      row = Repo.get!(Job, old_run.id)
      assert row.status == "started"
      assert row.attempted_by == "b@host:q"
    end

    test "a late failure does not bump attempts on the newer run" do
      old_run =
        insert(:job,
          worker_module: inspect(FailWorker),
          status: "started",
          attempted_by: "a@host:q",
          started_at: ago(7_200)
        )

      Repo.update_all(from(j in Job, where: j.id == ^old_run.id),
        set: [attempted_by: "b@host:q", started_at: ago(5)]
      )

      Worker.run_job(old_run)

      assert %{status: "started", attempts: 0} = Repo.get!(Job, old_run.id)
    end

    test "the run that still owns the row records its result" do
      job =
        insert(:job,
          worker_module: inspect(OkWorker),
          status: "started",
          attempted_by: "a@host:q",
          started_at: ago(5)
        )

      Worker.run_job(job)

      assert Repo.get!(Job, job.id).status == "completed"
    end
  end

  describe "pause holds across nodes (finding 3)" do
    test "a queue paused in the database is not claimed, whatever this node's cache says" do
      queue = insert(:queue)
      QueueCache.put(queue)
      insert(:job, queue_name: queue.name)

      # Paused by another node: the row changed, this node's cache did not.
      Repo.update_all(from(q in DistributedTaskQueue.Queue, where: q.id == ^queue.id),
        set: [paused: true]
      )

      assert {:error, :no_jobs} = DistributedTaskQueue.claim_job(queue.name, 1)
    end

    test "the cron scheduler skips a queue paused in the database" do
      queue = insert(:queue)
      QueueCache.put(queue)

      Repo.update_all(from(q in DistributedTaskQueue.Queue, where: q.id == ^queue.id),
        set: [paused: true]
      )

      cron = insert(:cron_job, queue_name: queue.name, overlap: true, next_run_at: ago(1))

      CronScheduler.fire_due_crons()

      refute Repo.exists?(from(j in Job, where: j.cron_job_id == ^cron.id))
    end
  end

  describe "add_job/2 (finding 4)" do
    test "refuses a queue that does not exist" do
      assert {:error, changeset} =
               DistributedTaskQueue.add_job(
                 "no-such-queue-#{System.unique_integer([:positive])}",
                 %{
                   "worker_module" => inspect(OkWorker),
                   "payload" => %{}
                 }
               )

      assert {"does not exist", _} = changeset.errors[:queue_name]
    end
  end

  describe "pruning finished jobs (finding 6)" do
    test "deletes old completed, cancelled and deleted jobs, keeps the rest" do
      queue = insert(:queue)
      old = naive_ago(10 * 86_400)

      gone =
        for status <- ~w(completed cancelled deleted),
            do: insert(:job, queue_name: queue.name, status: status, updated_at: old)

      kept = [
        insert(:job, queue_name: queue.name, status: "completed"),
        insert(:job, queue_name: queue.name, status: "pending", updated_at: old),
        insert(:job,
          queue_name: queue.name,
          status: "discarded",
          dead_letter: true,
          updated_at: old
        )
      ]

      assert {:ok, 3} = Reaper.prune_finished(7 * 86_400)

      for job <- gone, do: refute(Repo.get(Job, job.id))
      for job <- kept, do: assert(Repo.get(Job, job.id))
    end
  end

  describe "update_cron_job/2 (finding 7)" do
    test "changing only the timezone recomputes next_run_at" do
      {:ok, cron} =
        DistributedTaskQueue.create_cron_job(%{
          name: "tz-#{System.unique_integer([:positive])}",
          worker_module: inspect(OkWorker),
          queue_name: insert(:queue).name,
          cron_expression: "0 9 * * *",
          timezone: "Etc/UTC"
        })

      {:ok, updated} = DistributedTaskQueue.update_cron_job(cron, %{timezone: "Asia/Tokyo"})

      assert updated.next_run_at == CronJob.compute_next_run_at(updated)
      refute updated.next_run_at == cron.next_run_at
    end
  end

  describe "worker throws or exits (finding 9)" do
    for {name, mod} <- [throw: ThrowWorker, exit: ExitWorker] do
      test "a #{name} is recorded as a failed attempt, not left started" do
        job =
          insert(:job,
            worker_module: inspect(unquote(mod)),
            status: "started",
            attempted_by: "a@host:q",
            started_at: ago(1)
          )

        Worker.run_job(job)

        row = Repo.get!(Job, job.id)
        assert row.status == "retryable"
        assert row.error_message =~ "boom"
      end
    end
  end

  describe "dead-letter requeue (finding 10)" do
    test "clears which node last ran it, like retry does" do
      job =
        insert(:job,
          status: "discarded",
          dead_letter: true,
          attempts: 3,
          attempted_by: "a@host:q"
        )

      {:ok, requeued} = DistributedTaskQueue.requeue_dead_letter_job(job.id)

      assert requeued.status == "pending"
      assert is_nil(requeued.attempted_by)
    end

    test "requeue all moves every dead job back in one go" do
      queue = insert(:queue)
      {:ok, _} = DistributedTaskQueue.pause_queue(queue.name)

      for _ <- 1..3,
          do:
            insert(:job,
              queue_name: queue.name,
              status: "discarded",
              dead_letter: true,
              attempts: 3
            )

      assert {:ok, count} = DistributedTaskQueue.requeue_all_dead_letter_jobs()
      assert count >= 3
      refute Repo.exists?(from(j in Job, where: j.dead_letter == true))
    end
  end

  describe "backoff jitter (finding 11)" do
    test "failures at the same attempt do not all retry at the same instant" do
      queue = insert(:queue)

      delays =
        for _ <- 1..20 do
          job =
            insert(:job,
              queue_name: queue.name,
              worker_module: inspect(FailWorker),
              status: "started",
              started_at: ago(1),
              attempted_by: "a@host:q"
            )

          Worker.run_job(job)
          row = Repo.get!(Job, job.id)
          DateTime.diff(row.next_retry_at, DateTime.utc_now())
        end

      assert Enum.all?(delays, &(&1 in 13..20))
      assert length(Enum.uniq(delays)) > 1
    end
  end
end
