# frozen_string_literal: true

require 'bundler/setup'
require_relative './coverage' if ENV['COVERAGE']
require 'uringmachine'
require 'socket'
require 'minitest/autorun'
require 'securerandom'

STDOUT.sync = true
STDERR.sync = true

module ::Kernel
  # Returns true if binding to the given port requires privileges we lack.
  def privileged_port?(port)
    return false if Process.euid == 0

    start = File.read('/proc/sys/net/ipv4/ip_unprivileged_port_start').to_i rescue 1024
    port < start
  end

  def debug(**h)
    k, v = h.first
    h.delete(k)

    rest = h.inject(+'') { |s, (k, v)| s << "  #{k}: #{v.inspect}\n" }
    STDOUT.orig_write("#{k}=>#{v} #{caller[0]}\n#{rest}")
  end

  def trace(*args)
    STDOUT.orig_write(format_trace(args))
  end

  def format_trace(args)
    if args.first.is_a?(String)
      if args.size > 1
        format("%s: %p\n", args.shift, args)
      else
        format("%s\n", args.first)
      end
    else
      format("%p\n", args.size == 1 ? args.first : args)
    end
  end

  def monotonic_clock
    ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
  end
end

module Minitest::Assertions
  # def setup
  #   sleep 0.0001
  # end

  def assert_in_range exp_range, act
    msg = message(msg) { "Expected #{mu_pp(act)} to be in range #{mu_pp(exp_range)}" }
    assert exp_range.include?(act), msg
  end
end

class UMBaseTest < Minitest::Test
  # pull in UM constants
  UM.constants.each do |c|
    v = UM.const_get(c)
    const_set(c, v) if v.is_a?(Integer)
  end

  attr_accessor :machine

  def setup
    @machine = UM.new
    @machine.test_mode = true
  end

  def teardown
    return if !@machine

    @machine = nil

    # pending_fibers = @machine.pending_fibers
    # raise "leaked fibers: #{pending_fibers}" if pending_fibers.size > 0

    GC.start
  end

  def scheduler_calls_tally
    @scheduler.calls.map { it[:sym] }.tally
  end

  def assign_port
    @@port_assign_mutex ||= Mutex.new
    @@port_assign_mutex.synchronize do
      @@port ||= 1024 + SecureRandom.rand(60000)
      @@port += 1
    end
  end

  def make_tmp_file_tree(dir, spec)
    FileUtils.mkdir(dir) rescue nil
    spec.each do |k, v|
      fn = File.join(dir, k.to_s)
      case v
      when String
        IO.write(fn, v)
      when Hash
        FileUtils.mkdir(fn) rescue nil
        make_tmp_file_tree(fn, v)
      end
    end
    dir
  end
end

puts "Ruby: #{RUBY_VERSION}\nKernel: #{UringMachine.kernel_version}"
