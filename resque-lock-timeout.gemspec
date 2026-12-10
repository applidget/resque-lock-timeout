# frozen_string_literal: true
Gem::Specification.new do |s|
  s.name              = 'resque-lock-timeout'
  s.version           = '0.5.0'
  s.required_ruby_version = '>= 4.0'
  s.summary           = 'A Resque plugin adding locking, with optional timeout/deadlock handling to resque jobs.'
  s.license           = 'MIT'
  s.homepage          = 'http://github.com/lantins/resque-lock-timeout'
  s.email             = 'luke@lividpenguin.com'
  s.authors           = ['Luke Antins', 'Ryan Carver', 'Chris Wanstrath']

  s.files             = %w[README.md Rakefile LICENSE HISTORY.md]
  s.files            += Dir.glob('lib/**/*')
  s.files            += Dir.glob('test/**/*')

  s.add_dependency('resque', '>= 2.6', '< 4')

  s.description       = <<DESC
  A Resque plugin. Adds locking, with optional timeout/deadlock handling to
  resque jobs.

  Using a `lock_timeout` allows you to re-acquire the lock should your worker
  fail, crash, or is otherwise unable to release the lock.
  
  i.e. Your server unexpectedly looses power. Very handy for jobs that are
  recurring or may be retried.
DESC
end
