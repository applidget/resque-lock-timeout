# frozen_string_literal: true

require "#{File.dirname(__FILE__)}/test_helper"

class LockTest < Minitest::Test
  def setup
    $success = $lock_failed = $lock_expired = $enqueue_failed = 0
    Resque.redis.redis.flushall
    @worker = Resque::Worker.new(:test)
  end

  def test_resque_plugin_lint
    # will raise exception if were not a good plugin.
    assert Resque::Plugin.lint(Resque::Plugins::LockTimeout)
  end

  def test_version
    major, minor, = Resque::VERSION.split('.')

    assert_includes 2..3, major.to_i
    assert_operator minor.to_i, :>=, 0
  end

  def test_can_acquire_lock
    SlowJob.acquire_lock!

    assert_predicate SlowJob, :locked?, 'lock should be acquired'
  end

  def test_can_release_lock
    SlowJob.acquire_lock!

    assert_predicate SlowJob, :locked?, 'lock should be acquired'

    SlowJob.release_lock!

    refute_predicate SlowJob, :locked?, 'lock should have been released'
  end

  def test_lock_failed_callback
    FastJob.acquire_lock!

    assert_predicate FastJob, :locked?, 'lock should be acquired'

    FastJob.acquire_lock!

    assert_equal 1, $lock_failed, 'job callback should increment lock_failed'
  end

  def test_lock_without_timeout
    3.times { Resque.enqueue(SlowJob) }

    workers = []
    3.times do
      workers << Thread.new { @worker.process }
    end
    workers.each(&:join)

    assert_equal 1, $success, 'job should increment success'
  end

  def test_lock_is_released_on_success
    Resque.enqueue(FastJob)
    @worker.process

    assert_equal 1, $success, 'job should increment success'
    refute_predicate FastJob, :locked?, 'lock should have been released'
  end

  def test_lock_is_released_on_failure
    Resque.enqueue(FailingFastJob)
    @worker.process

    assert_equal 0, $success, 'job shouldnt increment success'
    refute_predicate FastJob, :locked?, 'lock should have been released'
  end

  if Process.respond_to?(:fork) && Gem::Version.new(Resque::VERSION) >= Gem::Version.new('1.20.0')
    def test_lock_is_released_on_dirty_exit
      Resque.enqueue(FailingKilledJob)
      job = @worker.reserve
      child = fork do
        Resque.redis.reconnect
        job.perform
      end
      Process.waitpid(child)

      assert_predicate FailingKilledJob, :locked?, 'the killed child should have left its lock behind'
      job.fail(Resque::DirtyExit.new)

      refute_predicate FailingKilledJob, :locked?, 'lock should have been released'
    end
  end

  def test_can_acquire_lock_with_timeout
    now = Time.now.to_i

    assert SlowWithTimeoutJob.acquire_lock!, 'acquire lock'

    lock = Resque.redis.get(SlowWithTimeoutJob.redis_lock_key)

    assert_operator (now + 58), :<, lock.to_i, 'lock expire time should be in the future'
  end

  def test_lock_with_timeout_expires_in_redis
    SlowWithTimeoutJob.acquire_lock!

    assert_includes 60..61, Resque.redis.ttl(SlowWithTimeoutJob.redis_lock_key)
  end

  def test_can_acquire_lock_with_a_duration_timeout
    now = Time.now.to_i

    assert DurationTimeoutJob.acquire_lock!, 'acquire lock'
    assert_operator (now + 58), :<, Resque.redis.get(DurationTimeoutJob.redis_lock_key).to_i
    assert_includes 60..61, Resque.redis.ttl(DurationTimeoutJob.redis_lock_key)
  end

  def test_loner_lock_with_timeout_expires_in_redis
    Resque.enqueue(LonelyTimeoutJob)

    assert_includes 60..61, Resque.redis.ttl(LonelyTimeoutJob.redis_loner_lock_key)
  end

  def test_lock_without_timeout_never_expires_in_redis
    SlowJob.acquire_lock!

    assert_equal(-1, Resque.redis.ttl(SlowJob.redis_lock_key))
  end

  def test_expired_lock_without_ttl_is_taken_over_with_a_ttl
    Resque.redis.set(SlowWithTimeoutJob.redis_lock_key, Time.now.to_i - 10)

    assert SlowWithTimeoutJob.acquire_lock!, 'an expired lock should be taken over'
    assert_predicate SlowWithTimeoutJob, :locked?
    assert_includes 60..61, Resque.redis.ttl(SlowWithTimeoutJob.redis_lock_key)
  end

  def test_lock_taken_without_a_timeout_is_taken_over_with_a_ttl
    Resque.redis.set(SlowWithTimeoutJob.redis_lock_key, true)

    assert SlowWithTimeoutJob.acquire_lock!, 'a lock without a timestamp should be taken over'
    assert_includes 60..61, Resque.redis.ttl(SlowWithTimeoutJob.redis_lock_key)
  end

  def test_held_lock_without_ttl_is_not_taken_over
    Resque.redis.set(SlowWithTimeoutJob.redis_lock_key, Time.now.to_i + 100)

    refute SlowWithTimeoutJob.acquire_lock!
    assert_equal(-1, Resque.redis.ttl(SlowWithTimeoutJob.redis_lock_key))
  end

  def test_refreshed_lock_keeps_expiring_in_redis
    SlowWithTimeoutJob.acquire_lock!
    SlowWithTimeoutJob.refresh_lock!

    assert_includes 60..61, Resque.redis.ttl(SlowWithTimeoutJob.redis_lock_key)
  end

  def test_lock_recovers_after_lock_timeout
    now = Time.now.to_i

    assert SlowWithTimeoutJob.acquire_lock!, 'acquire lock'
    refute SlowWithTimeoutJob.acquire_lock!, 'acquire lock fails'

    Resque.redis.set(SlowWithTimeoutJob.redis_lock_key, now - 40) # haxor timeout.

    assert SlowWithTimeoutJob.acquire_lock!, 'acquire lock, timeout expired'

    lock = Resque.redis.get(SlowWithTimeoutJob.redis_lock_key)

    assert_operator (now + 58), :<, lock.to_i
  end

  def test_lock_with_timeout
    3.times { Resque.enqueue(SlowWithTimeoutJob) }

    workers = []
    3.times do
      workers << Thread.new { @worker.process }
    end
    workers.each(&:join)

    assert_equal 1, $success, 'job should increment success'
  end

  def test_lock_expired_before_release
    Resque.enqueue(ExpireBeforeReleaseJob)
    @worker.process

    assert_equal 1, $success, 'job should increment success'
    assert $lock_expired, 'should be set by callback method'
    refute_predicate FastJob, :locked?, 'lock should not release'
  end

  def test_lock_with_specific_redis
    lock_redis = Redis.new(host: Resque.redis.client.host,
                           port: Resque.redis.client.port,
                           db: 1)
    SpecificRedisJob.lock_redis = lock_redis
    Resque.enqueue(SpecificRedisJob)

    thread = Thread.new { @worker.process }

    sleep 0.1
    # this is nil in Resque.redis since we make no attempt to add a resque:
    # prefix to the key
    assert_nil Resque.redis.get('specific_redis')
    assert lock_redis.get('specific_redis')

    thread.join

    assert_nil lock_redis.get('specific_redis')
    assert_equal 1, $success, 'job should increment success'
  end

  def test_lock_timeout_accepts_job_args
    # setup our time values.
    now = Time.now.to_i
    one_hour_ahead = now + 3600
    twelve_hours_ahead = (now + (3600 * 12))

    # 1 hour ahead.
    assert_operator VariableTimeoutJob.acquire_lock!(1), :>=, one_hour_ahead, 'lock should be 1 hour ahead'
    VariableTimeoutJob.release_lock!

    # 12 hours ahead.
    assert_operator VariableTimeoutJob.acquire_lock!(12), :>=, twelve_hours_ahead, 'lock should be 12 hours ahead'
    VariableTimeoutJob.release_lock!
  end

  def test_refresh_lock!
    # grab the lock.
    RefreshLockJob.acquire_lock!
    sleep 2

    # grab the initial lock timeout then refresh the lock.
    initial_lock = Resque.redis.get(RefreshLockJob.redis_lock_key).to_i
    RefreshLockJob.refresh_lock!

    # lock should now be at least 1 second more then the initial lock.
    latest_lock = Resque.redis.get(RefreshLockJob.redis_lock_key).to_i
    diff = latest_lock - initial_lock

    assert_operator diff, :>=, 1, 'diff between initial lock and refreshed lock should be at least 1 second'
  end

  def test_cannot_enqueue_two_loner_jobs
    assert Resque.enqueue(LonelyJob)
    refute Resque.enqueue(LonelyJob)
    assert_equal 1, Resque.size(:test), '1 job should be enqueued'

    assert Resque.enqueue(LonelyTimeoutJob)
    refute Resque.enqueue(LonelyTimeoutJob)
    assert_equal 2, Resque.size(:test), '2 jobs should be enqueued'
  end

  def test_loner_job_can_be_enqueued_again_after_being_dequeued
    assert Resque.enqueue(LonelyJob)
    Resque.dequeue(LonelyJob)

    refute_predicate LonelyJob, :enqueued?, 'dequeuing should release the loner lock'
    assert Resque.enqueue(LonelyJob), 'the job should be enqueued again'
    assert_equal 1, Resque.size(:test), '1 job should be enqueued'
  end

  def test_loner_job_with_timeout_can_be_enqueued_again_after_being_dequeued
    assert Resque.enqueue(LonelyTimeoutJob)
    Resque.dequeue(LonelyTimeoutJob)

    refute_predicate LonelyTimeoutJob, :enqueued?, 'dequeuing should release the loner lock'
    assert Resque.enqueue(LonelyTimeoutJob), 'the job should be enqueued again'
  end

  def test_dequeuing_with_arguments_releases_only_their_loner_lock
    Resque.enqueue(LonelyJob, 1)
    Resque.enqueue(LonelyJob, 2)
    Resque.dequeue(LonelyJob, 1)

    refute LonelyJob.enqueued?(1), 'the dequeued job should release its loner lock'
    assert LonelyJob.enqueued?(2), 'the other job should keep its loner lock'
  end

  def test_queue_inspection
    Resque.enqueue(LonelyJob)

    refute_predicate LonelyJob, :locked?, 'job is still in queue'
    assert_predicate LonelyJob, :loner_locked?, 'loner key should have been set'
    assert_predicate LonelyJob, :enqueued?, 'loner key should have been set'

    Resque.enqueue(SlowJob)

    refute_predicate SlowJob, :locked?, 'job is still in queue'
    refute_predicate SlowJob, :loner_locked?, 'no loner lock key should hae been created'
    refute_predicate SlowJob, :enqueued?, 'no loner lock key should hae been created'
  end

  def test_loner_job_should_not_be_enqued_if_already_running
    Resque.enqueue(LonelyJob)
    thread = Thread.new { @worker.process }

    sleep 0.1 # The LonelyJob should be running (perfom is 0.2 seconds long)
    Resque.enqueue(LonelyJob)

    assert_equal 0, Resque.size(:test)
    assert_equal 1, $enqueue_failed, 'One job callback should increment enqueue_failed'

    thread.join

    assert_equal 1, $success, 'One job should increment success'
  end

  def test_loner_job_with_timeout_should_not_be_enqued_if_already_running
    Resque.enqueue(LonelyTimeoutJob)
    thread = Thread.new { @worker.process }

    sleep 0.1 # Job should be running (perfom is 0.2 seconds long)
    Resque.enqueue(LonelyTimeoutJob)

    assert_equal 0, Resque.size(:test)
    assert_equal 1, $enqueue_failed, 'One job callback should increment enqueue_failed'

    thread.join

    assert_equal 1, $success, 'One job should increment success'
  end

  def test_loner_job_should_get_enqueued_if_timeout_expired
    Resque.enqueue(LonelyTimeoutExpiringJob)
    Thread.new { @worker.process }

    sleep 2.1 # Wait for job to finish.

    Resque.enqueue(LonelyTimeoutExpiringJob)

    assert_equal 1, Resque.size(:test),
                 'Should be able to enqueue a loner job if one previously finished after the timeout'
  end

  def test_loner_job_should_get_enqueued_if_previous_inline_job_finished
    Resque.inline = true
    Resque.enqueue(LonelyJob)
    Resque.inline = false

    sleep 0.5

    assert_equal 0, Resque.size(:test), 'Nothing should be in the queue'
    Resque.enqueue(LonelyJob)

    assert_equal 1, Resque.size(:test), 'Should have enqueued the job'
  end

  def test_exceptions_in_job_after_timeout_should_be_marked_as_failure
    Resque.enqueue(FailingAfterTimeoutJob)
    @worker.process

    assert_equal 1, Resque::Failure.count, 'Should have been marked as failure'
  end
end
