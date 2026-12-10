# frozen_string_literal: true

source 'https://rubygems.org'
gemspec

gem 'resque', ENV['RESQUE_VERSION'] if ENV['RESQUE_VERSION']

group :development, :test do
  gem 'activesupport', '>= 7.0'
  gem 'minitest', '~> 5.2'
  gem 'rake', '~> 13.0'
  gem 'rubocop', '~> 1.0'
  gem 'rubocop-minitest', '~> 0.38'
  gem 'yard', '~> 0.9'
end
