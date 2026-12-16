#!/usr/bin/env ruby
require 'yaml'

begin
  # Read the scalar node so YAML numeric coercion cannot turn 1.20 into 1.2.
  node = Psych.parse_file(ARGV.fetch(0)).root
  %w[targets ShellCraft settings base CURRENT_PROJECT_VERSION].each do |key|
    raise KeyError unless node.is_a?(Psych::Nodes::Mapping)
    matches = node.children.each_slice(2).select { |entry, _| entry.is_a?(Psych::Nodes::Scalar) && entry.value == key }
    raise KeyError unless matches.length == 1
    node = matches.first.last
  end
  raise KeyError unless node.is_a?(Psych::Nodes::Scalar)
  build = node.value
  unless build.match?(/\A[0-9]+(?:\.[0-9]+){0,2}\z/)
    abort 'Invalid CURRENT_PROJECT_VERSION: expected one to three numeric components'
  end
  puts build
rescue KeyError, Psych::Exception, SystemCallError, IndexError
  abort 'Unable to read CURRENT_PROJECT_VERSION from project configuration'
end
