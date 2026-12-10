# frozen_string_literal: true

dir = File.dirname(File.expand_path(__FILE__))
$LOAD_PATH.unshift "#{dir}/../lib"
$TESTING = true

require 'minitest/pride'
require 'minitest/autorun'

require 'active_support'
require 'active_support/core_ext/integer/time'

require 'resque-lock-timeout'
require "#{dir}/test_jobs"

# make sure we can run redis-server
unless system('which redis-server')
  puts '', '** `redis-server` was not found in your PATH'
  abort ''
end

# make sure we can shutdown the server using cli.
unless system('which redis-cli')
  puts '', '** `redis-cli` was not found in your PATH'
  abort ''
end

puts 'Starting redis for testing at localhost:9737...'

# Start redis server for testing.
`redis-server #{dir}/redis-test.conf`
50.times do
  break if `redis-cli -p 9737 ping 2>/dev/null`.strip == 'PONG'

  sleep 0.1
end
Resque.redis = '127.0.0.1:9737'

# After tests are complete, make sure we shutdown redis.
Minitest.after_run do
  `redis-cli -p 9737 shutdown nosave`
end
