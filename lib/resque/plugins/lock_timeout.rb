# frozen_string_literal: true

module Resque
  module Plugins
    # If you want only one instance of your job running at a time,
    # extend it with this module:
    #
    #   require 'resque-lock-timeout'
    #
    #   class UpdateNetworkGraph
    #     extend Resque::Plugins::LockTimeout
    #     @queue = :network_graph
    #
    #     def self.perform(repo_id)
    #       heavy_lifting
    #     end
    #   end
    #
    # If you wish to limit the duration a lock may be held for, you can
    # set/override `lock_timeout`. e.g.
    #
    #   class UpdateNetworkGraph
    #     extend Resque::Plugins::LockTimeout
    #     @queue = :network_graph
    #
    #     # lock may be held for upto an hour.
    #     @lock_timeout = 3600
    #
    #     def self.perform(repo_id)
    #       heavy_lifting
    #     end
    #   end
    #
    # If you wish that only one instance of the job defined by #identifier may be
    # enqueued or running, you can set/override `loner`. e.g.
    #
    #   class PdfExport
    #     extend Resque::Plugins::LockTimeout
    #     @queue = :exports
    #
    #     # only one job can be running/enqueued at a time. For instance a button
    #     # to run a PDF export. If the user clicks several times on it, enqueue
    #     # the job if and only if
    #     #   - the same export is not currently running
    #     #   - the same export is not currently queued.
    #     # ('same' being defined by `identifier`)
    #     @loner = true
    #
    #     def self.perform(repo_id)
    #       heavy_lifting
    #     end
    #   end
    module LockTimeout
      # Takes the lock unless it holds a timestamp that is not over yet.
      # A lock without a numeric timestamp (taken without a timeout) counts
      # as expired, and keys written without a TTL by older versions are
      # handled the same way.
      ACQUIRE_LOCK_SCRIPT = <<~LUA
        local current = tonumber(redis.call('GET', KEYS[1]))
        if current and current >= tonumber(ARGV[2]) then
          return 0
        end
        redis.call('SET', KEYS[1], ARGV[1], 'EX', ARGV[3])
        return 1
      LUA

      # @abstract You may override to implement a custom identifier,
      #           you should consider doing this if your job arguments
      #           are many/long or may not cleanly cleanly to strings.
      #
      # Builds an identifier using the job arguments. This identifier
      # is used as part of the redis lock key.
      #
      # @param [Array] args job arguments
      # @return [String, nil] job identifier
      def identifier(*args)
        args.join('-')
      end

      # Override to fully control the redis object used for storing
      # the locks.
      #
      # The default is Resque.redis
      #
      # @return [Redis] redis object
      def lock_redis
        Resque.redis
      end

      # Override to fully control the lock key used. It is passed
      # the job arguments.
      #
      # The default looks like this: `lock:<class name>:<identifier>`
      #
      # @param [Array] args job arguments
      # @return [String] redis key
      def redis_lock_key(*)
        ['lock', name, identifier(*)].compact.join(':')
      end

      # Builds lock key used by `@loner` option. Passed job arguments.
      #
      # The default looks like this: `loner:lock:<class name>:<identifier>`
      #
      # @param [Array] args job arguments
      # @return [String] redis key
      def redis_loner_lock_key(*)
        ['loner', redis_lock_key(*)].compact.join(':')
      end

      # Number of seconds the lock may be held for.
      # A value of 0 or below will lock without a timeout.
      #
      # @param [Array] args job arguments
      # @return [Integer]
      def lock_timeout(*_args)
        @lock_timeout ||= 0
      end

      # Whether one instance of the job should be running or enqueued.
      #
      # @param [Array] args job arguments
      # @return [TrueClass || FalseClass]
      def loner(*_args)
        @loner ||= false
      end

      # Checks if job is locked or loner locked (if applicable).
      #
      # @return [Boolean] true if the job is locked by someone
      def loner_locked?(*)
        locked?(*) || (loner && enqueued?(*))
      end

      # Convenience method to check if job is locked and lock did not expire.
      #
      # @return [Boolean] true if the job is locked by someone
      def locked?(*)
        inspect_lock(:redis_lock_key, *)
      end

      # Convenience method to check if a loner job is queued and lock did not expire.
      #
      # @return [Boolean] true if the job is already queued
      def enqueued?(*)
        inspect_lock(:redis_loner_lock_key, *)
      end

      # Check for existence of given key.
      #
      # @param [Array] args job arguments
      # @param [Symbol] lock_key_method the method returning redis key to lock
      # @return [Boolean] true if the lock exists
      def inspect_lock(lock_key_method, *)
        lock_until = lock_redis.get(send(lock_key_method, *))
        return lock_until.to_i > Time.now.to_i if lock_timeout(*).positive?

        !lock_until.nil?
      end

      # @abstract
      # Hook method; called when a were unable to acquire the lock.
      #
      # @param [Array] args job arguments
      def lock_failed(*args); end

      # @abstract
      # Hook method; called when a were unable to enqueue loner job.
      #
      # @param [Array] args job arguments
      def loner_enqueue_failed(*args); end

      # @abstract
      # Hook method; called when the lock expired before we released it.
      #
      # @param [Array] args job arguments
      def lock_expired_before_release(*args); end

      # @abstract
      # if the job is a `loner`, enqueue only if no other same job
      # is already running/enqueued
      #
      # @param [Array] args job arguments
      def before_enqueue_lock(*)
        return unless loner

        if locked?(*)
          # Same job is currently running
          loner_enqueue_failed(*)
          false
        else
          acquire_loner_lock!(*)
        end
      end

      # Try to acquire a lock for running the job.
      # @return [Boolean, Integer]
      def acquire_lock!(*)
        acquire_lock_impl!(:redis_lock_key, :lock_failed, *)
      end

      # Try to acquire a lock to enqueue a loner job.
      # @return [Boolean, Integer]
      def acquire_loner_lock!(*)
        acquire_lock_impl!(:redis_loner_lock_key, :loner_enqueue_failed, *)
      end

      # Generic implementation of the locking logic
      #
      # Returns false; when unable to acquire the lock.
      # * Returns true; when lock acquired, without a timeout.
      # * Returns timestamp; when lock acquired with a timeout, timestamp is
      #   when the lock timeout expires.
      #
      # @param [Symbol] lock_key_method the method returning redis key to lock
      # @param [Symbol] failed_hook the method called if lock failed
      # @param [Array] args job arguments
      # @return [Boolean, Integer]
      def acquire_lock_impl!(lock_key_method, failed_hook, *)
        acquired = false
        lock_key = send(lock_key_method, *)

        if lock_timeout(*).positive?
          # Acquire using the timeout algorithm.
          acquired, lock_until = acquire_lock_algorithm!(lock_key, *)
        elsif lock_redis.setnx(lock_key, true)
          # Acquire without using a timeout.
          acquired = true
        end

        send(failed_hook, *) unless acquired
        lock_until && acquired ? lock_until : acquired
      end

      # Atomically acquires the lock, or takes it over once its timestamp
      # is over. The key gets a TTL so a lock left by a dead worker does not
      # stay in Redis.
      #
      # @param [String] lock_key redis lock key
      # @param [Array] args job arguments
      def acquire_lock_algorithm!(lock_key, *)
        now = Time.now.to_i
        lock_until = now + lock_timeout(*)
        argv = [lock_until.to_s, now, lock_ttl(*)]
        acquired = lock_redis.eval(ACQUIRE_LOCK_SCRIPT, keys: [lock_key], argv:) == 1
        [acquired, lock_until]
      end

      # Seconds the lock key lives in Redis: one more than the timeout, so it
      # never disappears while its timestamp still holds the lock.
      #
      # @param [Array] args job arguments
      # @return [Integer]
      def lock_ttl(*)
        lock_timeout(*).ceil + 1
      end

      # Release the lock.
      #
      # @param [Array] args job arguments
      def release_lock!(*)
        lock_redis.del(redis_lock_key(*))
      end

      # Release the enqueue lock for loner jobs
      #
      # @param [Array] args job arguments
      def release_loner_lock!(*)
        lock_redis.del(redis_loner_lock_key(*))
      end

      # Refresh the lock.
      #
      # @param [Array] args job arguments
      def refresh_lock!(*)
        now = Time.now.to_i
        lock_until = now + lock_timeout(*)
        expiry = lock_timeout(*).positive? ? { ex: lock_ttl(*) } : {}
        lock_redis.set(redis_lock_key(*), lock_until, **expiry)
      end

      # Where the magic happens.
      #
      # @param [Array] args job arguments
      def around_perform_lock(*)
        lock_until = acquire_lock!(*)

        # Release loner lock as job has been dequeued
        release_loner_lock!(*) if loner

        # Abort if another job holds the lock.
        return unless lock_until

        begin
          yield
        ensure
          release_lock_after_perform(lock_until, *)
        end
      end

      # A lock acquired with a timeout may have expired, and been taken by
      # another worker, before the perform finished: it is then left alone.
      def release_lock_after_perform(lock_until, *)
        if lock_until != true && lock_until < Time.now.to_i
          lock_expired_before_release(*)
        else
          release_lock!(*)
        end
      end

      # Releases the enqueue lock of a loner job removed with Resque.dequeue.
      # Resque runs this hook with the arguments given to Resque.dequeue, so
      # dequeuing every job of a class only releases the lock of the jobs
      # without arguments.
      #
      # @param [Array] args job arguments
      def after_dequeue_lock(*)
        release_loner_lock!(*) if loner
      end

      def on_failure_lock(exception, *)
        # In case of a DirtyExit, the ensure block of the around hook is not called
        return unless exception.is_a?(Resque::DirtyExit)

        release_lock!(*)
      end
    end
  end
end
