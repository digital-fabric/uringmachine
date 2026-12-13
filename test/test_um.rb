# frozen_string_literal: true

require_relative 'helper'
require 'socket'
require 'tempfile'

class UringMachineTest < Minitest::Test
  def test_kernel_version
    v = UringMachine.kernel_version
    assert_kind_of Integer, v
    assert_in_range 600..712, v
  end

  def test_ruby_io_buffer_version
    v = UringMachine::RUBY_IO_BUFFER_VERSION
    assert_kind_of Integer, v
    assert_in_range 1..4, v
  end

  def test_ruby_fiber_scheduler_version
    v = UringMachine::RUBY_FIBER_SCHEDULER_VERSION
    assert_kind_of Integer, v
    assert_in_range 1..5, v
  end
end

class SizeTest < Minitest::Test
  def test_size_opt_default
    m = UM.new
    assert_equal 4096, m.size
  end

  def test_size_opt_custom
    m = UM.new(size: 13)
    assert_equal 13, m.size
  end

  def test_size_opt_effective_sq_size
    m = UM.new(size: 1)
    r, w = UM.pipe
    m.close_async(r)
    assert_equal 1, m.metrics[:ops_unsubmitted]
    assert_raises(UM::Error) { m.close_async(w) }

    m.submit
    m.close_async(w)
    assert_equal 1, m.metrics[:ops_unsubmitted]

    m.submit
    assert_equal 0, m.metrics[:ops_unsubmitted]
  end
end

class SQPOLLTest < Minitest::Test
  def test_sqpoll_mode
    m = UM.new()
    assert_equal false, m.sqpoll_mode?

    m = UM.new(sqpoll: true)
    assert_equal true, m.sqpoll_mode?

    m = UM.new(sqpoll: 1)
    assert_equal true, m.sqpoll_mode?
  end

  def test_sqpoll_timeout
    m = UM.new(sqpoll: 0.05)

    r, w = UM.pipe

    buf = nil
    t = Thread.new { buf = IO.new(r).readpartial(3) }

    # let SQPOLL worker thread timeout
    sleep(0.06)

    # SQE is prepared but not submitted
    m.write_async(w, 'foo')

    # thread should timeout
    t.join(0.03)
    assert_nil buf
  ensure
    t.kill rescue nil
  end

  def test_sqpoll_timeout_with_submit
    m = UM.new(sqpoll: 0.05)

    r, w = UM.pipe

    buf = nil
    t = Thread.new { buf = IO.new(r).readpartial(3) }

    # let SQPOLL worker thread timeout
    sleep(0.06)

    # SQE is prepared but not submitted
    m.write_async(w, 'foo')
    ret = m.submit
    assert_equal 1, ret

    # thread should timeout
    ret = t.join(0.1)
    assert_equal 'foo', buf
  ensure
    t.kill rescue nil
  end
end

class SidecarTest < Minitest::Test
  def test_sidecar_mode
    m = UM.new()
    assert_equal false, m.sidecar_mode?

    m = UM.new(sidecar: true)
    assert_equal true, m.sidecar_mode?
  end
end

class SubmitTest < UMBaseTest
  def test_submit
    _r, w = UM.pipe

    assert_equal 0, machine.pending_fibers.size
    machine.write_async(w, 'foo')
    machine.write_async(w, 'bar')
    machine.write_async(w, 'baz')
    assert_equal 0, machine.pending_fibers.size

    assert_equal 3, machine.metrics[:ops_pending]
    assert_equal 3, machine.submit
    assert_equal 0, machine.submit
    machine.snooze
    assert_equal 0, machine.metrics[:ops_pending]
  end
end

class SpinTest < UMBaseTest
  def test_spin
    x = nil
    f = machine.spin do
      x = :foo
    end

    assert_kind_of Fiber, f
    assert_nil x

    machine.snooze

    assert_equal :foo, x
  end

  def test_spin_with_unhandled_exception
    f = machine.spin { raise 'foo' }
    result = machine.join(f)
    assert_kind_of RuntimeError, result
  end
end

class SnoozeTest < UMBaseTest
  def test_snooze_while_sleeping_fiber
    f = machine.spin do
      machine.sleep(0.1)
    end

    t0 = monotonic_clock
    machine.snooze
    t1 = monotonic_clock
    assert_in_range 0..0.001, t1 - t0

    t0 = monotonic_clock
    machine.snooze
    t1 = monotonic_clock
    assert_in_range 0..0.001, t1 - t0
  ensure
    machine.schedule(f, nil)
    machine.join(f)
  end
end

class ScheduleTest < UMBaseTest
  def test_schedule_and_yield
    buf = []
    main = Fiber.current
    f = Fiber.new do |x|
      buf << [21, x]
      machine.schedule(main, 21)
      buf << 22
      x = machine.switch
      buf << [23, x]
    end

    buf << 11
    machine.schedule(f, 11)
    buf << 12
    x = machine.yield
    buf << [13, x]

    assert_equal [11, 12, [21, 11], 22, [13, 21]], buf
  end

  class CustomError < Exception
  end

  def test_schedule_exception
    buf = []
    f = Fiber.new do
      machine.yield # this should raise
    rescue Exception => e
      buf << e
      machine.switch
    end

    machine.schedule(f, nil)
    # start the f fiber
    machine.snooze

    # f fiber has yielded
    e = CustomError.new
    machine.schedule(f, e)
    machine.snooze

    assert_equal [e], buf
  end

  def test_schedule_exception2
    main = Fiber.current
    e = CustomError.new
    f = Fiber.new do
      machine.schedule(main, e)
      machine.switch
    end

    machine.schedule(f, nil)
    t0 = monotonic_clock

    # the call to schedule means an op is checked out
    assert_equal 0, machine.metrics[:ops_pending]
    # UM.debug("* before sleep")
    begin
      machine.sleep(1)
    rescue Exception => e2
      # UM.debug("* sleep exception")
    end
    # UM.debug("* after sleep")
    assert_equal 1, machine.metrics[:ops_pending]
    t1 = monotonic_clock

    assert_equal e2, e
    assert_in_range 0..0.1, t1 - t0
  end

  def test_terminate
    e = nil
    f = machine.spin do
      machine.sleep(1)
    rescue UM::Terminate => e
    end

    machine.snooze
    machine.terminate(f)
    machine.snooze
    assert_kind_of UM::Terminate, e
    assert_equal true, f.done?
  end

  def test_terminate_multi
    f1 = machine.spin { machine.sleep(1) }
    f2 = machine.spin { machine.sleep(1) }
    f3 = machine.spin { machine.sleep(1) }

    machine.snooze
    machine.terminate(f1, f2)
    machine.snooze
    assert_equal true, f1.done?
    assert_equal true, f2.done?
    assert_nil f3.done?

    machine.terminate(f3)
    machine.snooze
    assert_equal true, f3.done?
  end

  class TOError < StandardError; end

  def test_timeout
    buf = []
    begin
      buf << 1
      machine.timeout(0.01, TOError) do
        buf << 2
        machine.sleep(1)
        buf << 3
      end
      buf << 4
    rescue => e
      buf << 5
    end

    assert_equal 1, machine.metrics[:ops_pending]
    machine.snooze
    assert_equal 0, machine.metrics[:ops_pending]
    assert_equal [1, 2, 5], buf
    assert_kind_of TOError, e
  end

  def test_timeout_with_exception_instance
    res = nil
    e = TOError.new
    begin
      res = machine.timeout(0.01, e) {
        machine.sleep(1)
        :foo
      }
    rescue => res
    end

    assert_equal e, res
  end

  def test_timeout_with_raising_block
    e = nil
    begin
      machine.timeout(0.1, TOError) do
        raise 'hi'
      end
    rescue => e
    end

    assert_equal 1, machine.metrics[:ops_pending]
    machine.sleep(0.01) # wait for cancelled CQEs
    assert_equal 0, machine.metrics[:ops_pending]

    assert_kind_of RuntimeError, e
    assert_equal 'hi', e.message
  end

  def test_timeout_with_nothing_blocking
    v = machine.timeout(0.1, TOError) { 42 }

    assert_equal 42, v

    assert_equal 1, machine.metrics[:ops_pending]
    machine.sleep 0.01 # wait for cancelled CQE
    assert_equal 0, machine.metrics[:ops_pending]
  end

  def test_timeout_with_no_timeout
    _r, w = UM.pipe
    v = machine.timeout(0.1, TOError) { machine.write(w, 'foo') }

    assert_equal 3, v

    assert_equal 1, machine.metrics[:ops_pending]
    machine.sleep 0.01 # wait for cancelled CQE
    assert_equal 0, machine.metrics[:ops_pending]
  end

  class TO2Error < StandardError; end
  class TO3Error < StandardError; end

  def test_timeout_nested
    e = nil
    buf = []
    begin
      machine.timeout(0.04, TOError) do
        machine.timeout(0.02, TO2Error) do
          machine.timeout(0.03, TO3Error) do
            buf << machine.metrics[:ops_pending]
            machine.sleep(1)
          end
        end
      end
    rescue => e
    end

    assert_equal 3, machine.metrics[:ops_pending]
    machine.sleep(0.01) # wait for cancelled CQEs
    assert_equal 0, machine.metrics[:ops_pending]

    assert_kind_of TO2Error, e
    assert_equal [3], buf
  end
end

class SleepTest < UMBaseTest
  def test_sleep
    t0 = monotonic_clock
    assert_equal 0, machine.metrics[:ops_pending]
    assert_equal 0, machine.metrics[:ops_free]
    res = machine.sleep(0.1)
    assert_equal 0, machine.metrics[:ops_pending]
    assert_equal 256, machine.metrics[:ops_free]
    t1 = monotonic_clock
    assert_in_range 0.09..0.13, t1 - t0
    assert_equal 0.1, res
  end

  class C; end

  def test_sleep_interrupted
    t0 = monotonic_clock
    ret = machine.timeout(0.03, C) do
      machine.sleep 1
    end
    t1 = monotonic_clock
    assert_in_range 0.02..0.04, t1 - t0
    assert_kind_of C, ret
  end

  class D < StandardError; end

  def test_sleep_with_timeout
    t0 = monotonic_clock
    ret = begin
      machine.timeout(0.03, D) do
        machine.sleep 1
      end
    rescue => e
      e
    end
    t1 = monotonic_clock
    assert_in_range 0.02..0.04, t1 - t0
    assert_kind_of D, ret
  end

  def test_sleep_forever
    t0 = monotonic_clock
    ret = begin
      machine.timeout(0.03, D) do
        machine.sleep 0
      end
    rescue => e
      e
    end
    t1 = monotonic_clock
    assert_in_range 0.02..0.04, t1 - t0
    assert_kind_of D, ret
  end
end

class PeriodicallyTest < UMBaseTest
  class Cancel < StandardError; end

  def test_periodically
    count = 0
    cancel = 0

    t0 = monotonic_clock
    assert_equal 0, machine.metrics[:ops_pending]
    begin
      machine.periodically(0.01) do
        count += 1
        raise Cancel if count >= 5
      end
    rescue Cancel
      cancel = 1
    end
    machine.snooze
    assert_equal 0, machine.metrics[:ops_pending]
    t1 = monotonic_clock
    assert_equal 256, machine.metrics[:ops_free]
    assert_equal 5, count
    assert_in_range 0.05..0.14, t1 - t0
    assert_equal 1, cancel
  end

  def test_periodically_with_timeout
    count = 0
    cancel = 0

    t0 = monotonic_clock
    assert_equal 0, machine.metrics[:ops_pending]
    begin
      machine.timeout(0.05, Cancel) do
        machine.periodically(0.01) do
          count += 1
        end
      end
    rescue Cancel
      cancel = 1
    end
    assert_equal 1, cancel
    t1 = monotonic_clock
    assert_in_range 0.05..0.08, t1 - t0
    assert_in_range 4..6, count
    assert_equal 0, machine.metrics[:ops_pending]
    assert_equal 256, machine.metrics[:ops_free]
  end
end

class OpCountsTest < UMBaseTest
  def test_op_counts
    _r, w = IO.pipe

    assert_equal 0, machine.metrics[:ops_pending]
    assert_equal 0, machine.metrics[:ops_free]
    assert_equal 0, machine.metrics[:total_ops]
    machine.write_async(w.fileno, 'foo')
    assert_equal 1, machine.metrics[:ops_pending]
    assert_equal 255, machine.metrics[:ops_free]
    assert_equal 1, machine.metrics[:total_ops]
    machine.snooze
    assert_equal 0, machine.metrics[:ops_pending]
    assert_equal 256, machine.metrics[:ops_free]
    assert_equal 1, machine.metrics[:total_ops]

    machine.write_async(w.fileno, 'foo')
    assert_equal 1, machine.metrics[:ops_pending]
    assert_equal 255, machine.metrics[:ops_free]
    assert_equal 2, machine.metrics[:total_ops]
    machine.snooze
    assert_equal 0, machine.metrics[:ops_pending]
    assert_equal 256, machine.metrics[:ops_free]
    assert_equal 2, machine.metrics[:total_ops]
  end
end

class ReadTest < UMBaseTest
  def test_read
    r, w = IO.pipe
    w << 'foobar'

    buf = +''
    assert_equal 0, machine.metrics[:ops_pending]
    res = machine.read(r.fileno, buf, 3)
    assert_equal 0, machine.metrics[:ops_pending]
    assert_equal 3, res
    assert_equal 'foo', buf

    buf = +''
    res = machine.read(r.fileno, buf, 128)
    assert_equal 3, res
    assert_equal 'bar', buf

    w.close
    buf = +''
    res = machine.read(r.fileno, buf, 128)
    assert_equal 0, res
    assert_equal '', buf
  end

  def test_read_bad_fd
    _r, w = IO.pipe

    assert_raises(Errno::EBADF) do
      machine.read(w.fileno, +'', 8192)
    end
    assert_equal 0, machine.metrics[:ops_pending]
  end

  def test_read_with_buffer_offset
    buffer = +'foo'
    r, w = IO.pipe
    w << 'bar'

    result = machine.read(r.fileno, buffer, 100, buffer.bytesize)
    assert_equal 3, result
    assert_equal 'foobar', buffer
  end

  def test_read_with_negative_buffer_offset
    buffer = +'foo'

    r, w = IO.pipe
    w << 'bar'

    result = machine.read(r.fileno, buffer, 100, -1)
    assert_equal 3, result
    assert_equal 'foobar', buffer

    buffer = +'foogrr'

    r, w = IO.pipe
    w << 'bar'

    result = machine.read(r.fileno, buffer, 100, -4)
    assert_equal 3, result
    assert_equal 'foobar', buffer
  end

  def test_read_with_string_io
    require 'stringio'

    buffer = +'foo'
    sio = StringIO.new(buffer)

    r, w = IO.pipe
    w << 'bar'

    result = machine.read(r.fileno, buffer, 100, -1)
    assert_equal 3, result
    assert_equal 'foobar', sio.read

    w << 'baz'

    result = machine.read(r.fileno, buffer, 100, -1)
    assert_equal 3, result
    assert_equal 'baz', sio.read
  end

  def test_read_io_buffer
    r, w = UM.pipe
    machine.write(w, 'foobar')

    read_buffer = IO::Buffer.new(3)
    res = machine.read(r, read_buffer, 3)
    assert_equal 3, res
    assert_equal 'foo', read_buffer.get_string(0, 3)

    machine.close(w)

    res = machine.read(r, read_buffer, 6)
    assert_equal 3, res
    assert_equal 'bar', read_buffer.get_string(0, 3)
  end

  def test_read_io_buffer_resize
    r, w = UM.pipe
    machine.write(w, 'foobar')
    machine.close(w)

    read_buffer = IO::Buffer.new(3)
    res = machine.read(r, read_buffer, 6)
    assert_equal 6, res
    assert_equal 6, read_buffer.size
    assert_equal 'foobar', read_buffer.get_string(0, res)

    r, w = UM.pipe
    machine.write(w, 'foobar')
    machine.close(w)

    read_buffer = IO::Buffer.new(3)
    res = machine.read(r, read_buffer, 128, -1)
    assert_equal 6, res
    assert_equal 131, read_buffer.size
    assert_equal 'foobar', read_buffer.get_string(3, res)
  end

  def test_read_invalid_buffer
    r, _w = UM.pipe
    assert_raises(UM::Error) {
      machine.read(r, [], 3)
    }
    assert_equal 0, machine.metrics[:ops_pending]
    assert_equal 0, machine.metrics[:ops_free]
  end

  def test_read_with_file_offset
    fn = "/tmp/um_#{SecureRandom.hex}"
    IO.write(fn, 'foobar')

    fd = machine.open(fn, UM::O_RDONLY)
    buffer = +''
    result = machine.read(fd, buffer, 100, 0, 2)
    assert_equal 4, result
    assert_equal 'obar', buffer
  ensure
    machine.close(fd)
    FileUtils.rm(fn) rescue nil
  end
end

class ReadEachTest < UMBaseTest
  def test_read_each
    r, w = IO.pipe
    bufs = []

    f = Fiber.new do
      w << 'foo'
      machine.sleep 0.02
      w << 'bar'
      machine.sleep 0.02
      w << 'baz'
      machine.sleep 0.02
      w.close
      machine.switch
    end

    machine.schedule(f, nil)

    machine.read_each(r.fileno) do |buf|
      bufs << buf
    end

    assert_equal ['foo', 'bar', 'baz'], bufs
    assert_equal 0, machine.metrics[:ops_pending]
    assert_equal 256, machine.metrics[:ops_free]
  end

  # send once and close write fd
  def test_read_each_raising_1
    r, w = IO.pipe

    w << 'foo'
    w.close

    e = nil
    begin
      machine.read_each(r.fileno) do |buf|
        raise 'hi'
      end
    rescue => e
    end

    assert_kind_of RuntimeError, e
    assert_equal 'hi', e.message
    assert_equal 0, machine.metrics[:ops_pending]
    assert_equal 256, machine.metrics[:ops_free]
  end

  # send once and leave write fd open
  def test_read_each_raising_2
    r, w = IO.pipe

    w << 'foo'

    e = nil
    begin
      machine.read_each(r.fileno) do |buf|
        raise 'hi'
      end
    rescue => e
    end

    assert_kind_of RuntimeError, e
    assert_equal 'hi', e.message

    machine.snooze # in case the final CQE has not yet arrived
    assert_equal 0, machine.metrics[:ops_pending]
    assert_equal 256, machine.metrics[:ops_free]
  end

  # send twice
  def test_read_each_raising_3
    r, w = IO.pipe

    w << 'foo'
    w << 'bar'

    e = nil
    begin
      machine.read_each(r.fileno) do |buf|
        raise 'hi'
      end
    rescue => e
    end

    assert_kind_of RuntimeError, e
    assert_equal 'hi', e.message

    machine.snooze # in case the final CQE has not yet arrived
    assert_equal 0, machine.metrics[:ops_pending]
    assert_equal 256, machine.metrics[:ops_free]
  end

  def test_read_each_break
    r, w = IO.pipe

    t = Thread.new do
      sleep 0.1
      w << 'foo'
      sleep 0.1
      w.close
    end

    bufs = []
    machine.read_each(r.fileno) do |b|
      bufs << b
      break
    end

    assert_equal ['foo'], bufs
    machine.snooze # in case the final CQE has not yet arrived
    assert_equal 0, machine.metrics[:ops_pending]
    assert_equal 256, machine.metrics[:ops_free]
  ensure
    t&.kill
  end

  class TOError < StandardError; end

  def test_read_each_timeout
    r, _w = IO.pipe

    bufs = []
    e = nil
    begin
      machine.timeout(0.01, TOError) do
        machine.read_each(r.fileno) do |b|
          bufs << b
        end
      end
    rescue => e
    end

    assert_kind_of TOError, e
    assert_equal [], bufs
    machine.snooze # in case the final CQE has not yet arrived
    assert_equal 0, machine.metrics[:ops_pending]
    assert_equal 256, machine.metrics[:ops_free]
  end

  def test_read_each_close
  end

  def test_read_each_bad_file
    _r, w = IO.pipe

    assert_raises(Errno::EBADF) do
      machine.read_each(w.fileno)
    end
    assert_equal 0, machine.metrics[:ops_pending]
    assert_equal 256, machine.metrics[:ops_free]
  end
end

class WriteTest < UMBaseTest
  def test_write
    r, w = IO.pipe

    assert_equal 0, machine.metrics[:ops_pending]
    res = machine.write(w.fileno, 'foo')
    assert_equal 3, res
    assert_equal 0, machine.metrics[:ops_pending]
    assert_equal 'foo', r.readpartial(3)

    res = machine.write(w.fileno, 'bar', 2)
    assert_equal 2, res
    assert_equal 'ba', r.readpartial(3)
  end

  def test_write_bad_fd
    r, _w = IO.pipe

    assert_equal 0, machine.metrics[:ops_pending]
    assert_raises(Errno::EBADF) do
      machine.write(r.fileno, 'foo')
    end
    assert_equal 0, machine.metrics[:ops_pending]
    assert_equal 256, machine.metrics[:ops_free]
  end

  def test_write_zero_length
    r, w = IO.pipe

    res = machine.write(w.fileno, '')
    assert_equal 0, res

    res = machine.write(w.fileno, 'bar', 0)
    assert_equal 0, res

    buf = IO::Buffer.new(3)
    buf.set_string('baz')
    res = machine.write(w.fileno, buf, 0, 0)
    assert_equal 0, res

    w.close
    assert_equal '', r.read
  end

  def test_write_io_buffer
    r, w = UM.pipe

    msg = 'Hello world'
    write_buffer = IO::Buffer.new(msg.bytesize)
    write_buffer.set_string(msg, 0)

    machine.write(w, write_buffer)
    machine.close(w)

    str = +''
    machine.read(r, str, 8192)
    assert_equal msg, str
  end

  def test_write_io_buffer_with_len
    r, w = UM.pipe
    msg = 'Hello world'
    write_buffer = IO::Buffer.new(msg.bytesize)
    write_buffer.set_string(msg)

    machine.write(w, write_buffer, 5)
    machine.close(w)

    str = +''
    machine.read(r, str, 8192)
    assert_equal 'Hello', str

    r, w = UM.pipe
    msg = 'Hello world'
    write_buffer = IO::Buffer.new(msg.bytesize)
    write_buffer.set_string(msg)

    machine.write(w, write_buffer, -1)
    machine.close(w)

    str = +''
    machine.read(r, str, 8192)
    assert_equal 'Hello world', str
  end

  def test_write_invalid_buffer
    _r, w = UM.pipe
    assert_raises(UM::Error) {
      machine.write(w, [])
    }
    assert_equal 0, machine.metrics[:ops_pending]
    assert_equal 0, machine.metrics[:ops_free]
  end

  def test_write_with_file_offset
    fn = "/tmp/um_#{SecureRandom.hex}"
    IO.write(fn, 'foobar')

    fd = machine.open(fn, UM::O_WRONLY)
    result = machine.write(fd, 'baz', -1, 2)
    assert_equal 3, result
    assert_equal 'fobazr', IO.read(fn)
  ensure
    machine.close(fd)
    FileUtils.rm(fn) rescue nil
  end
end

class WritevTest < UMBaseTest
  def test_writev
    r, w = IO.pipe

    assert_equal 0, machine.metrics[:ops_pending]
    res = machine.writev(w.fileno, 'foo', 'bar', 'baz')
    assert_equal 9, res
    assert_equal 0, machine.metrics[:ops_pending]
    assert_equal 'foobarbaz', r.readpartial(9)

    res = machine.writev(w.fileno, 'oofoof', 'rabrab')
    assert_equal 12, res
    assert_equal 'oofoofrabrab', r.readpartial(12)
    assert_equal 0, machine.metrics[:ops_pending]
    assert_equal 256, machine.metrics[:ops_free]
  end

  def test_writev_incomplete
    r, w = UM.pipe
    strs = ['1' * 256, '2' * 30000, '3' * 256]
    total_len = strs.map(&:bytesize).reduce(:+)

    prelim_len = (65536 - 3);
    prelim_msg = '*' * prelim_len
    machine.write(w, prelim_msg)

    reads = []
    f = machine.spin {
      loop {
        buf = +''
        res = machine.read(r, buf, 8192)
        break if res == 0

        reads << buf
      }
    }

    res = machine.writev(w, *strs)
    assert_equal total_len, res

    machine.close(w)
    machine.join(f)

    msg_read = reads.join
    msg_expected = [prelim_msg, *strs].join

    assert_equal msg_expected, msg_read
    assert_equal 0, machine.metrics[:ops_pending]
    assert_equal 256, machine.metrics[:ops_free]
  ensure
    machine.close(w) rescue nil
    machine.close(r) rescue nil
    machine.join(f)
  end

  def test_writev_close_r
    r, w = UM.pipe
    strs = ['1' * 256, '2' * 30000, '3' * 256]

    prelim_len = (65536 - 3);
    prelim_msg = '*' * prelim_len
    machine.write(w, prelim_msg)

    f = machine.spin {
      buf = +''
      3.times { machine.read(r, buf, 8192) }
      machine.close(w)
    }

    assert_raises(Errno::EBADF) { machine.writev(w, *strs) }
    assert_equal 0, machine.metrics[:ops_pending]
    assert_equal 256, machine.metrics[:ops_free]
  ensure
    machine.close(w) rescue nil
    machine.close(r) rescue nil
    machine.join(f)
  end

  class TOError < StandardError; end

  def test_writev_timeout
    r, w = UM.pipe
    strs = ['1' * 256, '2' * 30000, '3' * 256]

    prelim_len = (65536 - 3);
    prelim_msg = '*' * prelim_len
    machine.write(w, prelim_msg)

    assert_raises(TOError) {
      machine.timeout(0.01, TOError) {
        machine.writev(w, *strs)
      }
    }

    assert_equal 0, machine.metrics[:ops_pending]
    assert_equal 256, machine.metrics[:ops_free]
  ensure
    machine.close(w) rescue nil
    machine.close(r) rescue nil
  end

  def test_writev_bad_fd
    r, _w = UM.pipe

    assert_equal 0, machine.metrics[:ops_pending]
    assert_raises(Errno::EBADF) do
      machine.writev(r, 'foo', 'bar')
    end
    assert_equal 0, machine.metrics[:ops_pending]
    assert_equal 256, machine.metrics[:ops_free]
  end

  def test_writev_zero_length
    r, w = IO.pipe

    res = machine.write(w.fileno, '')
    assert_equal 0, res
    assert_equal 0, machine.metrics[:ops_pending]
    assert_equal 0, machine.metrics[:ops_free]

    res = machine.writev(w.fileno, '', '')
    assert_equal 0, res
    assert_equal 0, machine.metrics[:ops_pending]
    assert_equal 0, machine.metrics[:ops_free]

    buf1 = IO::Buffer.new(0)
    buf2 = IO::Buffer.new(0)
    res = machine.writev(w.fileno, buf1, buf2)
    assert_equal 0, res

    w.close
    assert_equal '', r.read

    assert_equal 0, machine.metrics[:ops_pending]
    assert_equal 0, machine.metrics[:ops_free]
  end

  def test_writev_io_buffer
    r, w = UM.pipe

    buf1 = IO::Buffer.new(5)
    buf1.set_string('Hello')
    buf2 = IO::Buffer.new(6)
    buf2.set_string(' world')

    machine.writev(w, buf1, buf2)
    machine.close(w)

    str = +''
    machine.read(r, str, 8192)
    assert_equal 'Hello world', str
  end

  def test_writev_invalid_buffer
    _r, w = UM.pipe
    assert_raises(UM::Error) {
      machine.writev(w, 'abc', [])
    }
  end

  def test_writev_with_file_offset
    fn = "/tmp/um_#{SecureRandom.hex}"
    IO.write(fn, 'foobar')

    fd = machine.open(fn, UM::O_WRONLY)
    result = machine.writev(fd, 'bar', 'baz', 2)
    assert_equal 6, result
    assert_equal 'fobarbaz', IO.read(fn)
  ensure
    machine.close(fd)
    FileUtils.rm(fn) rescue nil
  end
end

class WriteAsyncTest < UMBaseTest
  def test_write_async
    r, w = IO.pipe

    assert_equal 0, machine.metrics[:ops_pending]
    machine.write_async(w.fileno, 'foo')
    assert_equal 1, machine.metrics[:ops_pending]

    machine.snooze while machine.metrics[:ops_pending] > 0
    assert_equal 0, machine.metrics[:ops_pending]
    assert_equal 256, machine.metrics[:ops_free]
    assert_equal 'foo', r.readpartial(3)
  end

  def test_write_async_dynamic_string
    r, w = IO.pipe

    assert_equal 0, machine.metrics[:ops_pending]
    str = "foo#{123}#{'bar' * 48}"
    len = str.bytesize
    machine.write_async(w.fileno, str)
    str = nil
    # GC.start
    assert_equal 1, machine.metrics[:ops_pending]
    assert_equal 255, machine.metrics[:ops_free]

    machine.snooze while machine.metrics[:ops_pending] > 0
    assert_equal 0, machine.metrics[:ops_pending]
    assert_equal 256, machine.metrics[:ops_free]
    assert_equal "foo#{123}#{'bar' * 48}", r.readpartial(len)
  end

  def test_write_async_bad_fd
    r, _w = IO.pipe

    assert_equal 0, machine.metrics[:ops_pending]
    machine.write_async(r.fileno, 'foo')
    assert_equal 1, machine.metrics[:ops_pending]
    assert_equal 255, machine.metrics[:ops_free]
    machine.snooze
    assert_equal 0, machine.metrics[:ops_pending]
    assert_equal 256, machine.metrics[:ops_free]
  end

  def test_write_async_io_buffer
    r, w = UM.pipe

    msg = 'Hello world'
    write_buffer = IO::Buffer.new(msg.bytesize)
    write_buffer.set_string(msg)

    machine.write_async(w, write_buffer)
    machine.snooze while machine.metrics[:ops_pending] > 0
    machine.close(w)

    str = +''
    machine.read(r, str, 8192)
    assert_equal msg, str
  end

  def test_write_async_invalid_buffer
    _r, w = UM.pipe

    assert_raises(UM::Error) { machine.write_async(w, []) }
    assert_equal 0, machine.metrics[:ops_pending]
    assert_equal 0, machine.metrics[:ops_free]
  end

  def test_write_async_with_len
    r, w = IO.pipe

    assert_equal 0, machine.metrics[:ops_pending]
    machine.write_async(w.fileno, 'foobar', 4)

    assert_equal 1, machine.metrics[:ops_pending]
    machine.snooze while machine.metrics[:ops_pending] > 0
    assert_equal 0, machine.metrics[:ops_pending]
    assert_equal 'foob', r.readpartial(6)
  end

  def test_write_async_with_file_offset
    fn = "/tmp/um_#{SecureRandom.hex}"
    IO.write(fn, 'foobar')

    fd = machine.open(fn, UM::O_WRONLY)
    machine.write_async(fd, 'baz', -1, 2)

    assert_equal 1, machine.metrics[:ops_pending]
    machine.snooze while machine.metrics[:ops_pending] > 0
    assert_equal 'fobazr', IO.read(fn)
  ensure
    machine.close(fd)
    FileUtils.rm(fn) rescue nil
  end
end

class CloseTest < UMBaseTest
  def test_close
    r, w = IO.pipe
    machine.write(w.fileno, 'foo')
    assert_equal 'foo', r.readpartial(3)

    assert_equal 0, machine.metrics[:ops_pending]
    machine.close(w.fileno)
    assert_equal 0, machine.metrics[:ops_pending]
    assert_equal '', r.read

    assert_raises(Errno::EBADF) { machine.close(w.fileno) }
  end

  def test_close_bad_fd
    _r, w = IO.pipe
    machine.close(w.fileno)

    assert_raises(Errno::EBADF) { machine.close(w.fileno) }
    assert_equal 0, machine.metrics[:ops_pending]
    assert_equal 256, machine.metrics[:ops_free]
  end
end

class CloseAsyncTest < UMBaseTest
  def test_close_async
    r, w = IO.pipe
    machine.write(w.fileno, 'foo')
    assert_equal 'foo', r.readpartial(3)

    assert_equal 0, machine.metrics[:ops_pending]
    machine.close_async(w.fileno) # fire and forget
    assert_equal 1, machine.metrics[:ops_pending]
    assert_equal 255, machine.metrics[:ops_free]
    machine.snooze
    assert_equal 0, machine.metrics[:ops_pending]
    assert_equal 256, machine.metrics[:ops_free]
    assert_equal '', r.read
  end
end

class ShutdownTest < UMBaseTest
  def test_shutdown
    c_fd, s_fd = UM.socketpair(UM::AF_UNIX, UM::SOCK_STREAM, 0)
    res = machine.send(c_fd, 'abc', 3, 0)
    assert_equal 3, res

    buf = +''
    res = machine.recv(s_fd, buf, 256, 0)
    assert_equal 3, res
    assert_equal 'abc', buf

    res = machine.shutdown(c_fd, UM::SHUT_WR)
    assert_equal 0, res

    assert_raises(Errno::EPIPE) { machine.send(c_fd, 'abc', 3, 0) }

    res = machine.shutdown(s_fd, UM::SHUT_RD)
    assert_equal 0, res

    res = machine.recv(s_fd, buf, 256, 0)
    assert_equal 0, res

    res = machine.shutdown(c_fd, UM::SHUT_RDWR)
    assert_equal 0, res

    assert_raises(Errno::EINVAL) { machine.shutdown(c_fd, -9999) }
  ensure
    machine.close(c_fd)
    machine.close(s_fd)
  end
end

class ShutdownAsyncTest < UMBaseTest
  def test_shutdown_async
    c_fd, s_fd = UM.socketpair(UM::AF_UNIX, UM::SOCK_STREAM, 0)
    res = machine.send(c_fd, 'abc', 3, 0)
    assert_equal 3, res

    buf = +''
    res = machine.recv(s_fd, buf, 256, 0)
    assert_equal 3, res
    assert_equal 'abc', buf

    res = machine.shutdown_async(c_fd, UM::SHUT_WR)
    assert_equal c_fd, res

    machine.sleep(0.01)
    assert_raises(Errno::EPIPE) { machine.send(c_fd, 'abc', 3, 0) }

    res = machine.shutdown_async(s_fd, UM::SHUT_RD)
    assert_equal s_fd, res

    res = machine.recv(s_fd, buf, 256, 0)
    assert_equal 0, res

    res = machine.shutdown_async(c_fd, UM::SHUT_RDWR)
    assert_equal c_fd, res
  ensure
    machine.close(c_fd)
    machine.close(s_fd)
  end

  def test_cancel_fd_async
    c_fd, s_fd = UM.socketpair(UM::AF_UNIX, UM::SOCK_STREAM, 0)
    f = machine.spin do
      machine.recv(s_fd, +'', 256, 0)
    rescue => e
      e
    end
    machine.snooze
    assert_equal 1, machine.metrics[:ops_pending]

    assert_equal s_fd, machine.cancel_fd_async(s_fd)
    assert_kind_of Errno::ECANCELED, machine.join(f)
    assert_equal 0, machine.metrics[:ops_pending]

    # the fd is still usable
    machine.send(c_fd, 'abc', 3, 0)
    buf = +''
    assert_equal 3, machine.recv(s_fd, buf, 256, 0)
  ensure
    machine.close(c_fd)
    machine.close(s_fd)
  end

  def test_cancel_fd_async_after_completion
    c_fd, s_fd = UM.socketpair(UM::AF_UNIX, UM::SOCK_STREAM, 0)
    f = machine.spin { machine.recv(s_fd, +'', 256, 0) }
    machine.snooze
    machine.send(c_fd, 'abc', 3, 0)
    # the recv may already have completed: the fiber is resumed once, with
    # either the result or ECANCELED
    machine.cancel_fd_async(s_fd)
    res = begin
      machine.join(f)
    rescue Errno::ECANCELED => e
      e
    end
    assert_includes [3, Errno::ECANCELED], res.is_a?(Exception) ? res.class : res
    assert_equal 0, machine.metrics[:ops_pending]
  ensure
    machine.close(c_fd)
    machine.close(s_fd)
  end
end

class AcceptTest < UMBaseTest
  def setup
    super
    @port = assign_port
    @server = TCPServer.open('127.0.0.1', @port)
  end

  def teardown
    @server&.close
    super
  end

  def test_accept
    conn = TCPSocket.new('127.0.0.1', @port)

    assert_equal 0, machine.metrics[:ops_pending]
    fd = machine.accept(@server.fileno)
    assert_equal 0, machine.metrics[:ops_pending]
    assert_kind_of Integer, fd
    assert fd > 0

    machine.write(fd, 'foo')
    buf = conn.readpartial(3)

    assert_equal 'foo', buf
  end
end

class AcceptEachTest < UMBaseTest
  def setup
    super
    @port = assign_port
    @server = TCPServer.open('127.0.0.1', @port)
  end

  def teardown
    @server&.close rescue nil
    super
  end

  def test_accept_each
    conns = []
    t = Thread.new do
      sleep 0.05
      3.times { conns << TCPSocket.new('127.0.0.1', @port) }
    end

    count = 0
    machine.accept_each(@server.fileno) do |fd|
      count += 1
      break if count == 3
    end

    assert_equal 3, count
    assert_equal 0, machine.metrics[:ops_pending]
    assert_equal 256, machine.metrics[:ops_free]
  ensure
    t&.kill
  end

  def test_accept_each_interrupted
    count = 0
    terminated = nil
    f = machine.spin do
      machine.accept_each(@server.fileno) do |fd|
        count += 1
        break if count == 3
      end
    rescue UM::Terminate
      terminated = true
    end

    s = TCPSocket.new('127.0.0.1', @port)
    machine.sleep(0.01)

    assert_equal 1, count
    refute terminated

    machine.schedule(f, UM::Terminate.new)
    machine.sleep(0.01)

    assert f.done?
    assert terminated

    assert_equal 0, machine.metrics[:ops_pending]
    assert_equal 256, machine.metrics[:ops_free]
  ensure
    s.close
  end

  def test_accept_each_closed
    count = 0
    done = nil
    machine.spin do
      machine.accept_each(@server.fileno) do |fd|
        count += 1
      end
    ensure
      done = true
    end

    s = TCPSocket.new('127.0.0.1', @port)
    machine.sleep(0.01)

    assert_equal 1, count
    refute done

    machine.close(@server.fileno)
    machine.sleep(0.01)
    refute done

    s = TCPSocket.new('127.0.0.1', @port)
    machine.sleep(0.01)

    assert_equal 2, count
    refute done
  ensure
    s.close rescue nil
  end

  def test_accept_each_shutdown
    count = 0
    done = nil
    e = nil
    machine.spin do
      machine.accept_each(@server.fileno) do |fd|
        count += 1
      end
    rescue => e
    ensure
      done = true
    end

    s = TCPSocket.new('127.0.0.1', @port)
    machine.sleep(0.01)

    assert_equal 1, count
    refute done

    machine.shutdown(@server.fileno, UM::SHUT_RD)
    machine.sleep(0.01)
    assert_equal true, done
    assert_nil e

    assert_raises(Errno::ECONNREFUSED) { TCPSocket.new('127.0.0.1', @port) }
  ensure
    s.close rescue nil
  end

  def test_accept_each_bad_fd
    assert_raises(Errno::ENOTSOCK) { machine.accept_each(STDOUT.fileno) }

    assert_equal 0, machine.metrics[:ops_pending]
    assert_equal 256, machine.metrics[:ops_free]
  end
end

class AcceptIntoQueueTest < UMBaseTest
  def setup
    super
    @port = assign_port
    @server = TCPServer.open('127.0.0.1', @port)
    @server_fd = @server.fileno
  end

  def teardown
    @server&.close rescue nil
    super
  end

  def test_accept_into_queue
    conns = []
    t = Thread.new do
      sleep 0.05
      3.times do
        conns << TCPSocket.new('127.0.0.1', @port)
      end
    end

    queue = UM::Queue.new
    f = machine.spin do
      machine.accept_into_queue(@server_fd, queue)
    end
    t.join
    machine.sleep(0.01)
    assert_equal 3, queue.count
    assert_equal 1, machine.metrics[:ops_pending]
    assert_equal 255, machine.metrics[:ops_free]
  ensure
    machine.close(@server_fd)
    machine.schedule(f, nil)
    machine.join(f)
    t&.kill
  end

  def test_accept_into_queue_interrupted
    terminated = nil
    queue = UM::Queue.new
    f = machine.spin do
      machine.accept_into_queue(@server_fd, queue)
    rescue UM::Terminate
      terminated = true
    end

    s = TCPSocket.new('127.0.0.1', @port)
    machine.sleep(0.01)

    assert_equal 1, queue.count
    refute terminated

    machine.schedule(f, UM::Terminate.new)
    machine.sleep(0.01)

    assert f.done?
    assert terminated

    assert_equal 0, machine.metrics[:ops_pending]
    assert_equal 256, machine.metrics[:ops_free]
  ensure
    s.close
  end

  def test_accept_into_queue_shutdown
    done = nil
    err = nil
    queue = UM::Queue.new
    f = machine.spin do
      machine.accept_into_queue(@server_fd, queue)
    rescue => err
    ensure
      done = true
    end

    s = TCPSocket.new('127.0.0.1', @port)
    machine.sleep(0.01)

    assert_equal 1, queue.count
    refute done

    machine.shutdown(@server_fd, UM::SHUT_RD)
    machine.sleep(0.01)

    assert f.done?
    assert done
    assert_nil err

    assert_equal 0, machine.metrics[:ops_pending]
    assert_equal 256, machine.metrics[:ops_free]
  ensure
    s.close
  end

  def test_accept_into_queue_bad_fd
    queue = UM::Queue.new
    assert_raises(Errno::ENOTSOCK) { machine.accept_into_queue(STDOUT.fileno, queue) }
    assert_equal 0, machine.metrics[:ops_pending]
    assert_equal 256, machine.metrics[:ops_free]
  end

  def test_accept_into_queue_bad_queue
    assert_raises(TypeError) { machine.accept_into_queue(@server_fd, nil) }
    assert_equal 0, machine.metrics[:ops_pending]
    assert_equal 0, machine.metrics[:ops_free]
  end
end

class SocketTest < UMBaseTest
  def test_socket
    assert_equal 0, machine.metrics[:ops_pending]
    fd = machine.socket(UM::AF_INET, UM::SOCK_DGRAM, 0, 0);
    assert_equal 0, machine.metrics[:ops_pending]
    assert_kind_of Integer, fd
    assert fd > 0

    assert_raises(Errno::EDESTADDRREQ) { machine.write(fd, 'foo') }
  end
end

class ConnectTest < UMBaseTest
  def setup
    super
    @port = assign_port
    @server = TCPServer.open('127.0.0.1', @port)
  end

  def teardown
    @server&.close
    super
  end

  def test_connect
    t = Thread.new do
      conn = @server.accept
      conn.write('foobar')
      sleep
    end

    fd = machine.socket(UM::AF_INET, UM::SOCK_STREAM, 0, 0)
    assert_equal 0, machine.metrics[:ops_pending]
    res = machine.connect(fd, '127.0.0.1', @port)
    assert_equal 0, machine.metrics[:ops_pending]
    assert_equal 0, res

    buf = +''
    res = machine.read(fd, buf, 42)
    assert_equal 6, res
    assert_equal 'foobar', buf
  ensure
    t&.kill
  end

  def test_connect_with_bad_addr
    fd = machine.socket(UM::AF_INET, UM::SOCK_STREAM, 0, 0);
    assert_equal 0, machine.metrics[:ops_pending]
    assert_equal 256, machine.metrics[:ops_free]
    assert_raises(Errno::ENETUNREACH) { machine.connect(fd, 'a.b.c.d', @port) }
    assert_equal 0, machine.metrics[:ops_pending]
    assert_equal 256, machine.metrics[:ops_free]
  end

  def test_connect_ipv6
    server = TCPServer.new('::1', 0)
    fd = machine.socket(UM::AF_INET6, UM::SOCK_STREAM, 0, 0)
    assert_equal 0, machine.connect(fd, '::1', server.addr[1])
    conn = server.accept
    assert_equal '::1', conn.remote_address.ip_address
  ensure
    conn&.close
    server&.close
    machine.close(fd) rescue nil
  end

  def test_connect_with_bad_ipv6_addr
    fd = machine.socket(UM::AF_INET6, UM::SOCK_STREAM, 0, 0)
    assert_raises(ArgumentError) { machine.connect(fd, '::zz', @port) }
    assert_raises(ArgumentError) { machine.connect(fd, 'fe80::1%nosuchif', @port) }
    assert_equal 0, machine.metrics[:ops_pending]
  ensure
    machine.close(fd) rescue nil
  end
end

class SendTest < UMBaseTest
  def setup
    super
    @port = assign_port
    @server = TCPServer.open('127.0.0.1', @port)
  end

  def teardown
    @server&.close
    super
  end

  def test_send
    t = Thread.new do
      conn = @server.accept
      str = conn.readpartial(42)
      conn.write("You said: #{str}")
      sleep
    end

    fd = machine.socket(UM::AF_INET, UM::SOCK_STREAM, 0, 0)
    res = machine.connect(fd, '127.0.0.1', @port)
    assert_equal 0, res

    res = machine.send(fd, 'foobar', 6, 0)
    assert_equal 6, res

    buf = +''
    res = machine.read(fd, buf, 42)
    assert_equal 16, res
    assert_equal 'You said: foobar', buf
  ensure
    t&.kill
  end

  def test_send_io_buffer
    @port = assign_port
    @server = TCPServer.open('127.0.0.1', @port)

    t = Thread.new do
      conn = @server.accept
      str = conn.readpartial(42)
      conn.write("You said: #{str} (#{str.bytesize})")
      sleep
    end

    fd = machine.socket(UM::AF_INET, UM::SOCK_STREAM, 0, 0)
    res = machine.connect(fd, '127.0.0.1', @port)
    assert_equal 0, res

    buffer = IO::Buffer.new(6)
    buffer.set_string('foobar')
    res = machine.send(fd, buffer, 6, 0)
    assert_equal 6, res

    buf = +''
    res = machine.read(fd, buf, 42)
    assert_equal 20, res
    assert_equal 'You said: foobar (6)', buf
  ensure
    t&.kill
    @server&.close
  end

  def test_send_io_buffer_negative_len
    t = Thread.new do
      conn = @server.accept
      str = conn.readpartial(42)
      conn.write("You said: #{str} (#{str.bytesize})")
      sleep
    end

    fd = machine.socket(UM::AF_INET, UM::SOCK_STREAM, 0, 0)
    res = machine.connect(fd, '127.0.0.1', @port)
    assert_equal 0, res

    buffer = IO::Buffer.new(6)
    buffer.set_string('foobar')
    res = machine.send(fd, buffer, -1, 0)
    assert_equal 6, res

    buf = +''
    res = machine.read(fd, buf, 42)
    assert_equal 20, res
    assert_equal 'You said: foobar (6)', buf

    assert_equal 0, machine.metrics[:ops_pending]
    assert_equal 256, machine.metrics[:ops_free]
  ensure
    t&.kill
  end

  def test_send_invalid_buffer
    t = Thread.new do
      conn = @server.accept
      str = conn.readpartial(42)
      conn.write("You said: #{str} (#{str.bytesize})")
      sleep
    end

    fd = machine.socket(UM::AF_INET, UM::SOCK_STREAM, 0, 0)
    res = machine.connect(fd, '127.0.0.1', @port)
    assert_equal 0, res

    assert_raises(UM::Error) { machine.send(fd, [], -1, 0) }

    assert_equal 0, machine.metrics[:ops_pending]
    assert_equal 256, machine.metrics[:ops_free]
  ensure
    t&.kill
  end
end

class SendvTest < UMBaseTest
  def setup
    super
    @s1, @s2 = UM.socketpair(UM::AF_UNIX, UM::SOCK_STREAM, 0)
  end

  def teardown
    machine.close(@s1)
    machine.close(@s2)
    super
  end

  def test_sendv
    ret = machine.sendv(@s1, 'foo', 'bar', 'baz')
    assert_equal 9, ret

    buf = +''
    ret = machine.read(@s2, buf, 8192)
    assert_equal 9, ret
    assert_equal 'foobarbaz', buf
    assert_equal 0, machine.metrics[:ops_pending]
    assert_equal 256, machine.metrics[:ops_free]
  end

  def test_sendv_io_buffer
    buf1 = IO::Buffer.new(6)
    buf1.set_string('foobar')

    buf2 = IO::Buffer.new(3)
    buf2.set_string('baz')

    ret = machine.sendv(@s1, buf1, buf2)
    assert_equal 9, ret

    buf = +''
    ret = machine.read(@s2, buf, 8192)
    assert_equal 9, ret
    assert_equal 'foobarbaz', buf
    assert_equal 0, machine.metrics[:ops_pending]
    assert_equal 256, machine.metrics[:ops_free]
  end

  def test_sendv_invalid_buffer
    assert_raises(UM::Error) { machine.sendv(@s1, [], 'abc') }
    assert_equal 0, machine.metrics[:ops_pending]
    assert_equal 0, machine.metrics[:ops_free]
  end
end

class RecvTest < UMBaseTest
  def setup
    super
    @port = assign_port
    @server = TCPServer.open('127.0.0.1', @port)
  end

  def teardown
    @server&.close
    super
  end

  def test_recv
    t = Thread.new do
      conn = @server.accept
      conn.write('foobar')
      sleep
    end

    fd = machine.socket(UM::AF_INET, UM::SOCK_STREAM, 0, 0)
    res = machine.connect(fd, '127.0.0.1', @port)
    assert_equal 0, res

    buf = +''
    res = machine.recv(fd, buf, 42, 0)
    assert_equal 6, res
    assert_equal 'foobar', buf
    assert_equal 0, machine.metrics[:ops_pending]
    assert_equal 256, machine.metrics[:ops_free]
  ensure
    t&.kill
  end

  def test_recv_io_buffer
    t = Thread.new do
      conn = @server.accept
      conn.write('foobar')
      sleep
    end

    fd = machine.socket(UM::AF_INET, UM::SOCK_STREAM, 0, 0)
    res = machine.connect(fd, '127.0.0.1', @port)
    assert_equal 0, res

    buf = IO::Buffer.new(12)
    res = machine.recv(fd, buf, 12, 0)
    assert_equal 6, res
    assert_equal 'foobar', buf.get_string(0, 6)
    assert_equal 0, machine.metrics[:ops_pending]
    assert_equal 256, machine.metrics[:ops_free]
  ensure
    t&.kill
  end

  def test_recv_invalid_fd
    buf = IO::Buffer.new(12)
    assert_raises(Errno::EBADF) {
      machine.recv(1001, buf, 12, 0)
    }
    assert_equal 0, machine.metrics[:ops_pending]
    assert_equal 256, machine.metrics[:ops_free]
  end

  def test_recv_invalid_buffer
    t = Thread.new do
      conn = @server.accept
      conn.write('foobar')
      sleep
    end

    fd = machine.socket(UM::AF_INET, UM::SOCK_STREAM, 0, 0)
    res = machine.connect(fd, '127.0.0.1', @port)
    assert_equal 0, res

    assert_raises(UM::Error) {
      res = machine.recv(fd, :foo, 12, 0)
    }
    assert_equal 0, machine.metrics[:ops_pending]
    assert_equal 256, machine.metrics[:ops_free]
  ensure
    t&.kill
  end
end

class RecvEachTest < UMBaseTest
  def setup
    super
    @port = assign_port
    @server = TCPServer.open('127.0.0.1', @port)
  end

  def teardown
    @server&.close
    super
  end

  def test_recv_each
    t = Thread.new do
      conn = @server.accept
      conn.write('abc')
      sleep 0.01
      conn.write('def')
      sleep 0.01
      conn.write('ghi')
      sleep 0.01
      conn.close
      sleep
    end

    fd = machine.socket(UM::AF_INET, UM::SOCK_STREAM, 0, 0)
    res = machine.connect(fd, '127.0.0.1', @port)
    assert_equal 0, res

    bufs = []

    machine.recv_each(fd, 0) do |buf|
      bufs << buf
    end
    assert_equal ['abc', 'def', 'ghi'], bufs
    assert_equal 0, machine.metrics[:ops_pending]
    assert_equal 256, machine.metrics[:ops_free]
  ensure
    t&.kill
  end

  class TOError < StandardError; end

  def test_recv_each_timeout
    t = Thread.new do
      @server.accept
      sleep
    end

    fd = machine.socket(UM::AF_INET, UM::SOCK_STREAM, 0, 0)
    res = machine.connect(fd, '127.0.0.1', @port)
    assert_equal 0, res

    bufs = []
    e = nil
    begin
      machine.timeout(0.01, TOError) do
        machine.recv_each(fd, 0) do |buf|
          bufs << buf
        end
      end
    rescue => e
    end
    assert_kind_of TOError, e
    assert_equal [], bufs
    assert_equal 0, machine.metrics[:ops_pending]
    assert_equal 256, machine.metrics[:ops_free]
  ensure
    t&.kill
  end

  def test_recv_each_shutdown
    t = Thread.new do
      @server.accept
      sleep
    end

    fd = machine.socket(UM::AF_INET, UM::SOCK_STREAM, 0, 0)
    res = machine.connect(fd, '127.0.0.1', @port)
    assert_equal 0, res

    bufs = []
    e = nil

    machine.spin {
      machine.sleep(0.01)
      machine.shutdown(fd, UM::SHUT_RDWR)
    }

    begin
      machine.recv_each(fd, 0) do |buf|
        bufs << buf
      end
    rescue => e
    end
    assert_nil e
    assert_equal [], bufs
    assert_equal 0, machine.metrics[:ops_pending]
    assert_equal 256, machine.metrics[:ops_free]
  ensure
    t&.kill
  end
end

class SendRecvFdTest < UMBaseTest
  def setup
    @s1_fd, @s2_fd = UM.socketpair(UM::AF_UNIX, UM::SOCK_STREAM, 0)
    super
  end

  def teardown
    [@s1_fd, @s2_fd].each { machine.close(it) rescue nil }
    super
  end

  class TOError < StandardError; end

  def test_send_recv_fd
    r_fd, w_fd = UM.pipe

    res = machine.send_fd(@s1_fd, w_fd)
    assert_equal w_fd, res

    fd = machine.recv_fd(@s2_fd)
    assert_kind_of Integer, fd
    refute_equal w_fd, fd

    machine.close(w_fd)
    machine.write(fd, 'foobar')
    machine.close(fd)

    buf = +''
    res = machine.read(r_fd, buf, 12)
    assert_equal 6, res
    assert_equal 'foobar', buf
  end

  def test_send_recv_fd_multi
    r_fd, w_fd = UM.pipe

    res = machine.send_fd(@s1_fd, w_fd)
    assert_equal w_fd, res

    w_fd2 = machine.recv_fd(@s2_fd)
    assert_kind_of Integer, w_fd2
    refute_equal w_fd, w_fd2

    res = machine.send_fd(@s1_fd, r_fd)
    assert_equal r_fd, res

    r_fd2 = machine.recv_fd(@s2_fd)
    assert_kind_of Integer, r_fd2
    refute_equal r_fd, r_fd2

    machine.close(w_fd)
    machine.write(w_fd2, 'foobar')
    machine.close(w_fd2)

    buf = +''
    res = machine.read(r_fd, buf, 12)
    assert_equal 6, res
    assert_equal 'foobar', buf
  ensure
    machine.close(r_fd) if r_fd rescue nil
    machine.close(w_fd) if w_fd rescue nil
    machine.close(r_fd2) if r_fd2 rescue nil
    machine.close(w_fd2) if w_fd2 rescue nil

  end

  def test_send_recv_fd_mixed_multi
    r_fd, w_fd = UM.pipe

    machine.send(@s1_fd, 'hi', 2, 0)
    buf = +''
    ret = machine.recv(@s2_fd, buf, 2, 0)
    assert_equal 2, ret
    assert_equal 'hi', buf

    res = machine.send_fd(@s1_fd, w_fd)
    assert_equal w_fd, res

    w_fd2 = machine.recv_fd(@s2_fd)
    assert_kind_of Integer, w_fd2
    refute_equal w_fd, w_fd2

    res = machine.send_fd(@s1_fd, r_fd)
    assert_equal r_fd, res

    r_fd2 = machine.recv_fd(@s2_fd)
    assert_kind_of Integer, r_fd2
    refute_equal r_fd, r_fd2

    machine.close(w_fd)
    machine.write(w_fd2, 'foobar')
    machine.close(w_fd2)

    buf = +''
    res = machine.read(r_fd, buf, 12)
    assert_equal 6, res
    assert_equal 'foobar', buf
  ensure
    machine.close(r_fd) if r_fd rescue nil
    machine.close(w_fd) if w_fd rescue nil
    machine.close(r_fd2) if r_fd2 rescue nil
    machine.close(w_fd2) if w_fd2 rescue nil

  end

  def test_send_recv_fd_inverse
    r_fd, w_fd = UM.pipe

    res = machine.send_fd(@s2_fd, w_fd)
    assert_equal w_fd, res

    fd = machine.recv_fd(@s1_fd)
    assert_kind_of Integer, fd
    refute_equal w_fd, fd

    machine.close(w_fd)
    machine.write(fd, 'foobar')
    machine.close(fd)

    buf = +''
    res = machine.read(r_fd, buf, 12)
    assert_equal 6, res
    assert_equal 'foobar', buf
  end

  def test_send_recv_fd_fork
    pid = fork do
      m = UM.new
      fd = m.recv_fd(@s2_fd)
      m.write(fd, 'Hello!')
    ensure
      m.close(fd) rescue nil
    end

    r_fd, w_fd = UM.pipe

    res = machine.send_fd(@s1_fd, w_fd)
    assert_equal w_fd, res
    Process.wait(pid)
    pid = nil
    machine.close(w_fd)

    buf = +''
    len = machine.timeout(1, TOError) { machine.read(r_fd, buf, 12) }
    assert_equal 6, len
    assert_equal 'Hello!', buf
  ensure
    if pid
      Process.kill('KILL', pid) rescue nil
      Process.wait(pid) rescue nil
    end
    machine.close(r_fd) rescue nil
    machine.close(w_fd) rescue nil
  end

  def test_send_recv_fd_fork_mixed_msgs
    skip

    pid = fork do
      m = UM.new
      buf = +''
      ret = m.recv(@s2_fd, buf, 128, 0)
      p forked_recv: buf, ret: ret
      ret = m.send(@s2_fd, buf, buf.bytesize, 0)
      p forked_send: buf, ret: ret
      fd = m.recv_fd(@s2_fd)
      p forked_recv_fd: fd
      ret = m.send(@s2_fd, buf, buf.bytesize, 0)
      p forked_send: buf, ret: ret

      m.write(fd, 'foo')
    ensure
      m.close(fd) if fd rescue nil
    end

    buf = +''

    machine.send(@s1_fd, 'coocoo', 6, 0)
    machine.recv(@s1_fd, buf, 128, 0)
    assert_equal 'coocoo', buf

    r_fd, w_fd = UM.pipe
    machine.send_fd(@s1_fd, w_fd)
    machine.recv(@s1_fd, buf, 128, 0)
    assert_equal 'coocoo', buf

    machine.read(r_fd, buf, 128)
    assert_equal 'foo', buf
  ensure
    if pid
      Process.kill('KILL', pid) rescue nil
      Process.wait(pid) rescue nil
    end
    machine.close(r_fd) rescue nil
    machine.close(w_fd) rescue nil
  end

  def test_send_fd_bad_sock_fd
    _r_fd, w_fd = UM.pipe
    assert_raises(Errno::ENOTSOCK) { machine.send_fd(0, w_fd) }
  end

  def test_send_fd_bad_fd
    assert_raises(TypeError) { machine.send_fd(@s1_fd, nil) }
    assert_raises(Errno::EBADF) { machine.send_fd(@s1_fd, 1111) }
  end

  def test_recv_fd_bad_msg
    buf = "\0" * 1000
    machine.write(@s1_fd, buf)

    assert_raises(Errno::EINVAL) {
      res = machine.recv_fd(@s2_fd)
      p res: res
    }
  end
end

class BindTest < UMBaseTest
  def setup
    super
    @port = assign_port
  end

  def test_bind
    assert_equal 0, machine.metrics[:ops_pending]
    fd = machine.socket(UM::AF_INET, UM::SOCK_DGRAM, 0, 0)
    res = machine.bind(fd, '127.0.0.1', @port)
    assert_equal 0, res
    assert_equal 0, machine.metrics[:ops_pending]

    peer = UDPSocket.new
    peer.connect('127.0.0.1', @port)
    peer.send 'foo', 0

    buf = +''
    res = machine.recv(fd, buf, 8192, 0)
    assert_equal 3, res
    assert_equal 'foo', buf
  end

  def test_bind_ipv6
    fd = machine.socket(UM::AF_INET6, UM::SOCK_DGRAM, 0, 0)
    assert_equal 0, machine.bind(fd, '::1', 0)
    addr = Socket.for_fd(fd).tap { it.autoclose = false }.local_address
    assert_equal '::1', addr.ip_address

    assert_raises(ArgumentError) { machine.bind(fd, '::zz', 0) }
    assert_equal 0, machine.metrics[:ops_pending]
  ensure
    machine.close(fd) rescue nil
  end

  def test_bind_invalid_args
    assert_equal 0, machine.metrics[:ops_pending]

    fd = machine.socket(UM::AF_INET, UM::SOCK_DGRAM, 0, 0)
    assert_raises(Errno::EACCES) { machine.bind(fd, 'foo.bar.baz', 3) }
    assert_raises(Errno::EBADF) { machine.bind(-3, '127.0.01', 1234) }

    assert_equal 0, machine.metrics[:ops_pending]
    assert_equal 256, machine.metrics[:ops_free]
  end
end

class ListenTest < UMBaseTest
  def setup
    super
    @port = assign_port
  end

  def test_listen
    fd = machine.socket(UM::AF_INET, UM::SOCK_STREAM, 0, 0)
    machine.bind(fd, '127.0.0.1', @port)
    res = machine.listen(fd, 5)
    assert_equal 0, res
    assert_equal 0, machine.metrics[:ops_pending]

    conn = nil
    t = Thread.new do
      sleep 0.01
      conn = TCPSocket.new('127.0.0.1', @port)
    end

    conn_fd = machine.accept(fd)
    t.join
    assert_kind_of TCPSocket, conn

    machine.send(conn_fd, 'foo', 3, 0)

    buf = conn.readpartial(42)
    assert_equal 'foo', buf
  ensure
    t&.kill
  end
end

class ConstTest < UMBaseTest
  def test_constants
    assert_equal UM::SOCK_STREAM, UM::SOCK_STREAM
  end
end

class GetSetSockOptTest < UMBaseTest
  def test_getsockopt_setsockopt
    fd = machine.socket(UM::AF_INET, UM::SOCK_STREAM, 0, 0)
    reuseaddr = machine.getsockopt(fd, UM::SOL_SOCKET, UM::SO_REUSEADDR)
    assert_equal 0, reuseaddr

    res = machine.setsockopt(fd, UM::SOL_SOCKET, UM::SO_REUSEADDR, true)
    assert_equal 0, res

    reuseaddr = machine.getsockopt(fd, UM::SOL_SOCKET, UM::SO_REUSEADDR)
    assert_equal 1, reuseaddr
  end
end

class SynchronizeTest < UMBaseTest
  def test_synchronize_single
    m = UM::Mutex.new

    buf = []
    machine.synchronize(m) do
      buf << 1
    end
    machine.synchronize(m) do
      buf << 2
    end

    assert_equal [1, 2], buf
    assert_equal 0, machine.metrics[:ops_pending]
    assert_equal 0, machine.metrics[:ops_free]
  end

  class MyError < StandardError; end

  def test_synchronize_exception
    m = UM::Mutex.new

    buf = []
    assert_raises(MyError) {
      machine.synchronize(m) do
        raise MyError
        buf << 1
      end
    }
    machine.synchronize(m) do
      buf << 2
    end

    assert_equal [2], buf
    assert_equal 0, machine.metrics[:ops_pending]
    assert_equal 0, machine.metrics[:ops_free]
  end

  def test_synchronize_pair
    m = UM::Mutex.new
    buf = []

    f1 = Fiber.new do
      machine.synchronize(m) do
        buf << 11
        machine.sleep(0.01)
        buf << 12
      end
      buf << 13
      machine.switch
    end

    f2 = Fiber.new do
      machine.synchronize(m) do
        buf << 21
        machine.sleep(0.01)
        buf << 22
      end
      buf << 23
      machine.switch
    end

    machine.schedule(f1, nil)
    machine.schedule(f2, nil)

    machine.sleep(0.03)
    assert_equal [11, 12, 13, 21, 22, 23], buf
    assert_equal 0, machine.metrics[:ops_pending]
    assert_equal 256, machine.metrics[:ops_free]
  end

  def test_synchronize_multi
    mutex = UM::Mutex.new
    buf = []
    fibers = (1..8).map { |i|
      machine.spin do
        machine.synchronize(mutex) do
          buf << (i * 10) + 1
          machine.sleep(0.01)
          buf << (i * 10) + 2
        end
        machine.snooze
        buf << (i * 10) + 3
      end
    }

    machine.join(*fibers)
    assert_equal [11, 12, 21, 13, 22, 31, 23, 32, 41, 33, 42, 51, 43, 52, 61, 53, 62, 71, 63, 72, 81, 73, 82, 83], buf
    assert_equal 0, machine.metrics[:ops_pending]
    assert_equal 256, machine.metrics[:ops_free]
  end
end

class QueueTest < UMBaseTest
  def test_push_pop_1
    q = UM::Queue.new
    assert_equal 0, q.count
    machine.push(q, :foo)
    machine.push(q, :bar)
    assert_equal 2, q.count

    assert_equal :bar, machine.pop(q)
    assert_equal 1, q.count
    assert_equal :foo, machine.pop(q)
    assert_equal 0, q.count
  end

  def test_push_pop_2
    q = UM::Queue.new
    buf = []

    machine.spin do
      buf << [1, machine.pop(q)]
    end

    machine.spin do
      buf << [2, machine.pop(q)]
    end

    machine.snooze
    assert_equal [], buf
    assert_equal 2, machine.metrics[:ops_pending]

    machine.push(q, :foo)
    assert_equal 1, q.count
    machine.snooze
    assert_equal 1, machine.metrics[:ops_pending]
    machine.snooze
    assert_equal [[1, :foo]], buf

    machine.push(q, :bar)
    assert_equal 1, q.count

    2.times { machine.snooze }
    assert_equal [[1, :foo], [2, :bar]], buf
    assert_equal 0, q.count
  end

  def test_push_pop_3
    q = UM::Queue.new
    buf = []

    machine.push(q, :foo)
    machine.push(q, :bar)
    assert_equal 2, q.count

    f1 = Fiber.new do
      buf << [1, machine.pop(q)]
      machine.switch
    end
    machine.schedule(f1, nil)

    f2 = Fiber.new do
      buf << [2, machine.pop(q)]
      machine.switch
    end
    machine.schedule(f2, nil)

    machine.snooze

    assert_equal [[1, :bar], [2, :foo]], buf.sort
    assert_equal 0, q.count
  end

  def test_push_pop_4
    q = UM::Queue.new
    buf = []

    machine.push(q, :foo)
    assert_equal 1, q.count

    f1 = Fiber.new do
      buf << [1, machine.pop(q)]
      machine.switch
    end
    machine.schedule(f1, nil)

    f2 = Fiber.new do
      buf << [2, machine.pop(q)]
      machine.switch
    end
    machine.schedule(f2, nil)

    machine.snooze
    assert_equal [[1, :foo]], buf

    machine.push(q, :bar)
    2.times { machine.snooze }
    assert_equal [[1, :foo], [2, :bar]], buf
  end

  def test_push_shift_1
    q = UM::Queue.new

    machine.push(q, :foo)
    machine.push(q, :bar)
    machine.push(q, :baz)

    assert_equal :foo, machine.shift(q)
    assert_equal :bar, machine.shift(q)
    assert_equal :baz, machine.shift(q)
  end

  def test_shift_unshift_1
    q = UM::Queue.new

    machine.unshift(q, :foo)
    machine.unshift(q, :bar)
    machine.unshift(q, :baz)

    assert_equal :baz, machine.shift(q)
    assert_equal :bar, machine.shift(q)
    assert_equal :foo, machine.shift(q)
  end

  def test_shift_exception_value
    q = UM::Queue.new
    machine.unshift(q, Exception.new("foo"))

    e = machine.shift(q)
    assert_kind_of Exception, e
    assert_equal "foo", e.message
  end

  def test_cross_thread_push_shift
    q = UM::Queue.new

    t1 = Thread.new {
      m = UM.new
      3.times { m.push(q, it) }
    }

    items = []

    t2 = Thread.new {
      m = UM.new
      3.times {
        i = m.shift(q)
        items << i
        m.sleep(0.01)
      }
    }

    [t1, t2].each(&:join)

    assert_equal [0, 1, 2], items
  end

  def test_cross_thread_cross_queue_comms
    worker_queue = UM::Queue.new

    buf = []
    t1 = Thread.new {
      m = UM.new
      (1..10).each {
        q = UM::Queue.new
        m.push(worker_queue, [q, it])
        res = m.shift(q)
        buf << res
      }
    }

    t2 = Thread.new {
      m = UM.new
      loop do
        q, v = m.shift(worker_queue)
        break if q == :STOP

        res = v * 10
        m.push(q, res)
      end
    }

    t1.join
    machine.push(worker_queue, :STOP)
    t2.join

    assert_equal (1..10).map { it * 10 }, buf
  ensure
    t1.kill rescue nil
    t2.kill rescue nil
  end
end

class OpenTest < UMBaseTest
  def setup
    super
    @fn = "/tmp/um_#{SecureRandom.hex}"
  end

  def teardown
    FileUtils.rm(@fn) rescue nil
  end

  def test_open
    fd = machine.open(@fn, UM::O_CREAT | UM::O_WRONLY)
    assert_kind_of Integer, fd
    assert File.file?(@fn)

    machine.write(fd, 'foo')
    machine.close(fd)

    assert_equal 'foo', IO.read(@fn)
  end

  def test_open_with_block
    res = machine.open(@fn, UM::O_CREAT | UM::O_WRONLY) do |fd|
      machine.write(fd, 'bar')
      fd
    end

    assert_kind_of Integer, res
    assert_raises(Errno::EBADF) { machine.close(res) }
    assert_equal 'bar', IO.read(@fn)
  end

  def test_open_bad_arg
    assert_raises(Errno::ENOENT) { machine.open(@fn, UM::O_RDONLY) }
    assert_raises(Errno::ENOENT) { machine.open(@fn, UM::O_RDONLY) {} }
  end
end

class PipeTest < UMBaseTest
  def test_pipe
    rfd, wfd = UM.pipe
    ret = machine.write(wfd, 'foo')
    assert_equal 3, ret

    ret = machine.close(wfd)
    assert_equal wfd, ret

    buf = +''
    ret = machine.read(rfd, buf, 8192)

    assert_equal 3, ret
    assert_equal 'foo', buf

    ret = machine.close(rfd)
    assert_equal rfd, ret
  end
end

class SocketpairTest < UMBaseTest
  def test_socketpair
    rfd, wfd = UM.socketpair(UM::AF_UNIX, UM::SOCK_STREAM, 0)
    ret = machine.write(wfd, 'foo')
    assert_equal 3, ret

    ret = machine.close(wfd)
    assert_equal wfd, ret

    buf = +''
    ret = machine.read(rfd, buf, 8192)

    assert_equal 3, ret
    assert_equal 'foo', buf

    ret = machine.close(rfd)
    assert_equal rfd, ret
  end
end

class PidfdTest < UMBaseTest
  def test_pidfd_open
    # machine.sidecar_stop
    pid = fork { exit 13 }
    # machine.sidecar_start
    fd = UM.pidfd_open(pid)
    assert_kind_of Integer, fd

    pid2, status = machine.waitid(P_PIDFD, fd, UM::WEXITED)
    assert_equal pid, pid2
    assert_equal 13, status
  ensure
    machine.close(fd) rescue nil
    Process.wait(pid) rescue nil
  end

  def test_pidfd_open_invalid_pid
    assert_raises(SystemCallError) { UM.pidfd_open(Process.pid + 1) }
  end

  def test_pidfd_send_signal
    fd = UM.pidfd_open(Process.pid)
    buf = []
    trap('SIGUSR1') { buf << :SIGUSR1 }

    ret = UM.pidfd_send_signal(fd, UM::SIGUSR1)
    assert_equal fd, ret
    sleep 0.01

    assert_equal [:SIGUSR1], buf
  ensure
    machine.close(fd) rescue nil
  end

  def test_pidfd_send_signal_test
    fd = UM.pidfd_open(Process.pid)
    buf = []
    trap('SIGUSR1') { buf << :SIGUSR1 }

    ret = UM.pidfd_send_signal(fd, 0)
    assert_equal fd, ret
    sleep 0.01
    assert_equal [], buf

    pid = fork { exit 13 }
    fd2 = UM.pidfd_open(pid)
    assert_kind_of Integer, fd2

    Process.wait(pid)
    assert_raises(SystemCallError) { UM.pidfd_send_signal(fd2, 0) }
  ensure
    machine.close(fd) rescue nil
    machine.close(fd2) rescue nil
    Process.wait(pid) rescue nil
  end
end

class PollTest < UMBaseTest
  def test_poll
    rfd, wfd = UM.pipe

    events = []
    machine.spin do
      events << :pre
      events << machine.poll(rfd, UM::POLLIN)
      events << :post
    end

    machine.snooze
    assert_equal [:pre], events

    machine.write(wfd, 'foo')
    machine.snooze
    assert_equal [:pre, UM::POLLIN, :post], events

    ret = machine.poll(wfd, UM::POLLOUT)
    assert_equal UM::POLLOUT, ret

    machine.close(rfd)
    ret = machine.poll(wfd, UM::POLLOUT | UM::POLLERR)
    assert_equal UM::POLLOUT | UM::POLLERR, ret
  end

  def test_poll_bad_fd
    assert_raises(Errno::EBADF) { machine.poll(9876, POLLIN) }
    assert_equal 0, machine.metrics[:ops_pending]
    assert_equal 256, machine.metrics[:ops_free]
  end
end

class SelectTest < UMBaseTest
  def test_select
    rfd1, wfd1 = UM.pipe
    rfd2, wfd2 = UM.pipe

    events = []
    machine.spin do
      events << 1
      events << machine.select([rfd1, rfd2], [], [])
      machine.snooze
      events << 2
      events << machine.select([rfd1, rfd2], [], [])
      events << 3
      machine.snooze
      events << machine.select([], [wfd1, wfd2], [])
      events << 4
    end

    machine.snooze
    assert_equal [1], events

    machine.write(wfd1, 'foo')
    machine.snooze
    assert_equal [1, [[rfd1], [], []]], events

    machine.write(wfd2, 'foo')
    2.times { machine.snooze }
    assert_equal [1, [[rfd1], [], []], 2, [[rfd1, rfd2], [], []], 3], events

    2.times { machine.snooze }

    assert_equal [
      1, [[rfd1], [], []],
      2, [[rfd1, rfd2], [], []],
      3, [[], [wfd1, wfd2], []],
      4
    ], events

    machine.close(rfd1)
    machine.close(rfd2)
    assert_equal 0, machine.metrics[:ops_pending]
    assert_equal 256, machine.metrics[:ops_free]
  end

  def test_select_single
    rfd1, wfd1 = UM.pipe

    events = []
    machine.spin do
      events << 1
      events << machine.select([rfd1], [], [])
      events << 2
      machine.snooze
      events << machine.select([], [wfd1], [])
      events << 3
    end

    machine.snooze
    assert_equal [1], events

    machine.write(wfd1, 'foo')
    machine.snooze
    assert_equal [1, [[rfd1], [], []], 2], events

    3.times { machine.snooze }
    assert_equal [1, [[rfd1], [], []], 2, [[], [wfd1], []], 3], events

    machine.close(rfd1)
    machine.close(wfd1)
    assert_equal 0, machine.metrics[:ops_pending]
    assert_equal 256, machine.metrics[:ops_free]
  end

  def test_select_empty
    ret = machine.select([], [], [])
    assert_equal [[], [], []], ret
    assert_equal 0, machine.metrics[:ops_pending]
    assert_equal 0, machine.metrics[:ops_free]
  end

  def test_select_bad_fd
    assert_raises(Errno::EBADF) { machine.select([9876, 9877], [], []) }

    # we get one CQE with EBADF, the other one is cancelled and discarded
    assert_equal 0, machine.metrics[:ops_pending]
    assert_equal 255, machine.metrics[:ops_free]

    # a second CQE with -ECANCELED, released
    machine.snooze
    assert_equal 256, machine.metrics[:ops_free]
  end
end

class WaitidTest < UMBaseTest
  def test_waitid
    msg = 'hello from child'
    _rfd, wfd = UM.pipe
    child_pid = fork do
      m = UM.new
      m.write(wfd, msg)
      m.close(wfd)
      exit 42
    end

    pid, status = machine.waitid(UM::P_PID, child_pid, UM::WEXITED)
    assert_equal child_pid, pid
    assert_equal 42, status
    assert_equal 0, machine.metrics[:ops_pending]
    assert_equal 256, machine.metrics[:ops_free]
  ensure
    Process.wait(child_pid) rescue nil
  end

  def test_waitid_invalid_pid
    assert_raises(Errno::ECHILD) {
      machine.waitid(UM::P_PID, Process.pid + 1, UM::WEXITED)
    }

    assert_equal 0, machine.metrics[:ops_pending]
    assert_equal 256, machine.metrics[:ops_free]
  end

  def test_waitid_invalid_idtype
    assert_raises(Errno::EINVAL) {
      machine.waitid(1234, 0, UM::WEXITED)
    }

    assert_equal 0, machine.metrics[:ops_pending]
    assert_equal 256, machine.metrics[:ops_free]
  end

  def test_waitid_invalid_options
    assert_raises(Errno::EINVAL) {
      machine.waitid(P_ALL, 0, 1234)
    }

    assert_equal 0, machine.metrics[:ops_pending]
    assert_equal 256, machine.metrics[:ops_free]
  end

  def test_waitid_P_ALL
    msg = 'hello from child'
    _rfd, wfd = UM.pipe
    child_pid = fork do
      m = UM.new
      m.write(wfd, msg)
      m.close(wfd)
      exit 42
    end

    pid, status = machine.waitid(UM::P_ALL, 0, UM::WEXITED)
    assert_equal child_pid, pid
    assert_equal 42, status
    assert_equal 0, machine.metrics[:ops_pending]
    assert_equal 256, machine.metrics[:ops_free]
  ensure
    Process.wait(child_pid) rescue nil
  end

  def test_waitid_P_PGID
    msg = 'hello from child'
    _rfd, wfd = UM.pipe
    child_pid = fork do
      m = UM.new
      m.write(wfd, msg)
      m.close(wfd)
      exit 42
    end

    pid, status = machine.waitid(UM::P_PGID, Process.getpgrp, UM::WEXITED)
    assert_equal child_pid, pid
    assert_equal 42, status
    assert_equal 0, machine.metrics[:ops_pending]
    assert_equal 256, machine.metrics[:ops_free]
  ensure
    Process.wait(child_pid) rescue nil
  end

  def test_waitid_status
    skip "waitid_status not available" if !machine.respond_to?(:waitid_status)

    msg = 'hello from child'
    _rfd, wfd = UM.pipe
    pid = fork do
      m = UM.new
      m.write(wfd, msg)
      m.close(wfd)
      exit 42
    end

    status = machine.waitid_status(UM::P_PID, pid, UM::WEXITED)
    assert_kind_of Process::Status, status
    assert_equal pid, status.pid
    assert_equal 42, status.exitstatus
  ensure
    Process.wait(pid) rescue nil
  end

  def test_waitid_status_invalid_pid
    skip "waitid_status not available" if !machine.respond_to?(:waitid_status)

    assert_raises(Errno::ECHILD) {
      machine.waitid_status(UM::P_PID, Process.pid + 1, UM::WEXITED)
    }
  end

  def test_waitid_status_invalid_idtype
    skip "waitid_status not available" if !machine.respond_to?(:waitid_status)

    assert_raises(Errno::EINVAL) {
      machine.waitid_status(1234, 0, UM::WEXITED)
    }
  end

  def test_waitid_status_invalid_options
    skip "waitid_status not available" if !machine.respond_to?(:waitid_status)

    assert_raises(Errno::EINVAL) {
      machine.waitid_status(P_ALL, 0, 1234)
    }
  end

  def test_waitid_status_P_ALL
    skip "waitid_status not available" if !machine.respond_to?(:waitid_status)

    msg = 'hello from child'
    _rfd, wfd = UM.pipe
    pid = fork do
      m = UM.new
      m.write(wfd, msg)
      m.close(wfd)
      exit 42
    end

    status = machine.waitid_status(UM::P_ALL, 0, UM::WEXITED)
    assert_kind_of Process::Status, status
    assert_equal pid, status.pid
    assert_equal 42, status.exitstatus
  ensure
    Process.wait(pid) rescue nil
  end

  def test_waitid_status_P_PGID
    skip "waitid_status not available" if !machine.respond_to?(:waitid_status)

    msg = 'hello from child'
    _rfd, wfd = UM.pipe
    pid = fork do
      m = UM.new
      m.write(wfd, msg)
      m.close(wfd)
      exit 42
    end

    status = machine.waitid_status(UM::P_PGID, Process.getpgrp, UM::WEXITED)
    assert_kind_of Process::Status, status
    assert_equal pid, status.pid
    assert_equal 42, status.exitstatus
  ensure
    Process.wait(pid) rescue nil
  end
end

class StatxTest < UMBaseTest
  def test_statx
    io = File.open(__FILE__, 'r')
    ustat = machine.statx(io.fileno, nil, UM::AT_EMPTY_PATH, UM::STATX_ALL)
    rstat = File.stat(__FILE__)

    assert_equal rstat.dev,         ustat[:dev]
    assert_equal rstat.ino,         ustat[:ino]
    assert_equal rstat.mode,        ustat[:mode]
    assert_equal rstat.nlink,       ustat[:nlink]
    assert_equal rstat.uid,         ustat[:uid]
    assert_equal rstat.gid,         ustat[:gid]
    assert_equal rstat.rdev,        ustat[:rdev]
    assert_equal rstat.size,        ustat[:size]
    assert_equal rstat.blksize,     ustat[:blksize]
    assert_equal rstat.blocks,      ustat[:blocks]
    assert_equal rstat.atime.to_i,  ustat[:atime].to_i
    assert_equal rstat.ctime.to_i,  ustat[:ctime].to_i
    assert_equal rstat.mtime.to_i,  ustat[:mtime].to_i

    ustat2 = machine.statx(UM::AT_FDCWD, __FILE__, 0, UM::STATX_ALL)
    assert_equal rstat.dev,         ustat2[:dev]
    assert_equal rstat.ino,         ustat2[:ino]
    assert_equal rstat.mode,        ustat2[:mode]
    assert_equal rstat.nlink,       ustat2[:nlink]
    assert_equal rstat.uid,         ustat2[:uid]
    assert_equal rstat.gid,         ustat2[:gid]
    assert_equal rstat.rdev,        ustat2[:rdev]
    assert_equal rstat.size,        ustat2[:size]
    assert_equal rstat.blksize,     ustat2[:blksize]
    assert_equal rstat.blocks,      ustat2[:blocks]
    assert_equal rstat.atime.to_i,  ustat2[:atime].to_i
    assert_equal rstat.ctime.to_i,  ustat2[:ctime].to_i
    assert_equal rstat.mtime.to_i,  ustat2[:mtime].to_i

    assert_equal 0, machine.metrics[:ops_pending]
    assert_equal 256, machine.metrics[:ops_free]
  ensure
    io.close
  end

  def test_statx_mask
    fd = machine.open(__FILE__, UM::O_RDONLY)
    ustat = machine.statx(fd, nil, UM::AT_EMPTY_PATH, UM::STATX_MTIME | UM::STATX_SIZE)
    rstat = File.stat(__FILE__)

    assert_equal rstat.size,        ustat[:size]
    assert_equal rstat.mtime.to_i,  ustat[:mtime].to_i
    assert_equal 0, machine.metrics[:ops_pending]
    assert_equal 256, machine.metrics[:ops_free]
  ensure
    machine.close_async(fd)
  end

  def test_statx_bad_path
    assert_raises(Errno::ENOENT) {
      machine.statx(UM::AT_FDCWD, 'foobar', 0, UM::STATX_ALL)
    }

    assert_equal 0, machine.metrics[:ops_pending]
    assert_equal 256, machine.metrics[:ops_free]
  end
end

class ForkTest < UMBaseTest
  def test_fork
    parent_rfd, child_wfd = UM.pipe
    child_rfd, parent_wfd = UM.pipe

    child_pid = fork do
      # we cannot use the same machine after fork
      m = UM.new
      buf = +''
      m.read(child_rfd, buf, 8192)
      m.write(child_wfd, buf, buf.bytesize)
      m.close(child_wfd)
    rescue Exception => e
      puts 'c' * 40
      p e
      puts e.backtrace.join("\n")
    end

    ret = machine.write(parent_wfd, 'foo')
    assert_equal 3, ret

    ret = machine.close(parent_wfd)
    assert_equal parent_wfd, ret

    buf = +''
    ret = machine.read(parent_rfd, buf, 8192)

    assert_equal 3, ret
    assert_equal 'foo', buf
  ensure
    Process.kill(:SIGKILL, child_pid)
    Process.wait(child_pid) rescue nil
  end
end

class MetricsTest < UMBaseTest
  def test_metrics_empty
    assert_equal({
      size:                   4096,
      total_ops:              0,
      total_switches:         0,
      total_waits:            0,
      ops_pending:            0,
      ops_unsubmitted:        0,
      ops_runqueue:           0,
      ops_free:               0,
      ops_transient:          0,
      buffers_allocated:      0,
      buffers_free:           0,
      segments_free:          0,
      buffer_space_allocated: 0,
      buffer_space_commited:  0
    }, machine.metrics)
  end

  def test_metrics_size
    m = UM.new
    assert_equal 4096, m.metrics[:size]

    m = UM.new(size: 13)
    assert_equal 13, m.metrics[:size]
  end

  def test_metrics_total_counters
    r, w = UM.pipe
    machine.write(w, 'foo')
    assert_equal 1, machine.metrics[:total_ops]
    assert_equal 1, machine.metrics[:total_switches]
    assert_equal 1, machine.metrics[:total_waits]
    machine.write_async(w, 'bar')
    assert_equal 2, machine.metrics[:total_ops]
    assert_equal 1, machine.metrics[:total_switches]
    assert_equal 1, machine.metrics[:total_waits]
    machine.snooze
    assert_equal 2, machine.metrics[:total_ops]
    assert_equal 2, machine.metrics[:total_switches]
    assert_equal 2, machine.metrics[:total_waits]
    machine.close(w)
    assert_equal 3, machine.metrics[:total_ops]
    assert_equal 3, machine.metrics[:total_switches]
    assert_equal 3, machine.metrics[:total_waits]
  ensure
    machine.close(r) rescue nil
    machine.close(w) rescue nil
  end

  def test_metrics_total_switches
    f1 = machine.spin { 3.times { machine.snooze } }
    f2 = machine.spin { machine.sleep(0.01) }
    assert_equal 0, machine.metrics[:total_switches]
    machine.snooze
    assert_equal 3, machine.metrics[:total_switches]
    machine.snooze
    assert_equal 5, machine.metrics[:total_switches]
    machine.join(f2)
    assert_equal 9, machine.metrics[:total_switches]
  ensure
    machine.join(f1, f2)
  end

  def test_metrics_total_waits
    r, w = UM.pipe

    machine.sleep(0.001)
    assert_equal 1, machine.metrics[:total_waits]

    machine.write_async(w, 'foo')
    assert_equal 1, machine.metrics[:total_waits]

    res = machine.read(r, +'', 3)
    assert_equal 2, machine.metrics[:total_waits]
    assert_equal 3, res

    machine.close_async(w)
    assert_equal 2, machine.metrics[:total_waits]

    machine.snooze
    assert_equal 3, machine.metrics[:total_waits]
  ensure
    machine.close(r) rescue nil
    machine.close(w) rescue nil
  end

  def ops_metrics
    machine.metrics.values_at(
      :ops_pending,
      :ops_unsubmitted,
      :ops_runqueue,
      :ops_free,
      :ops_transient
    )
  end

  def test_metrics_ops
    _r, w = UM.pipe

    f = machine.spin { machine.sleep(0.001) }
    assert_equal [0, 0, 1, 255, 0], ops_metrics
    machine.snooze
    assert_equal [1, 0, 0, 255, 0], ops_metrics
    machine.join(f)
    assert_equal [0, 0, 0, 256, 0], ops_metrics

    machine.write_async(w, 'foo')
    assert_equal [1, 1, 0, 255, 1], ops_metrics
    machine.submit
    assert_equal [1, 0, 0, 255, 1], ops_metrics
    machine.snooze
    assert_equal [0, 0, 0, 256, 0], ops_metrics

    machine.write_async(w, 'foo')
    assert_equal [1, 1, 0, 255, 1], ops_metrics
    machine.snooze
    assert_equal [0, 0, 0, 256, 0], ops_metrics
  ensure
    machine.join(f)
  end
end

class ProfileModeTest < UMBaseTest
  def test_profile_mode_empty
    assert_equal false, machine.profile_mode?
    assert_equal([
      :size, :total_ops, :total_switches, :total_waits, :ops_pending,
      :ops_unsubmitted, :ops_runqueue, :ops_free, :ops_transient,
      :buffers_allocated, :buffers_free, :segments_free,
      :buffer_space_allocated, :buffer_space_commited
    ], machine.metrics.keys)

    machine.profile_mode = true
    assert_equal true, machine.profile_mode?
    assert_equal([
      :size, :total_ops, :total_switches, :total_waits, :ops_pending,
      :ops_unsubmitted, :ops_runqueue, :ops_free, :ops_transient,
      :buffers_allocated, :buffers_free, :segments_free,
      :buffer_space_allocated, :buffer_space_commited,
      :time_total_cpu, :time_total_wait,
    ], machine.metrics.keys)

    machine.profile_mode = false
    assert_equal false, machine.profile_mode?
    assert_equal([
      :size, :total_ops, :total_switches, :total_waits, :ops_pending,
      :ops_unsubmitted, :ops_runqueue, :ops_free, :ops_transient,
      :buffers_allocated, :buffers_free, :segments_free,
      :buffer_space_allocated, :buffer_space_commited
    ], machine.metrics.keys)
  end

  def test_profile_mode_total_times
    skip "TODO: make profile mode usable in in sidecar mode"

    machine.profile_mode = true
    machine.sleep(0.01)
    assert_in_range 0.0..0.0005, machine.metrics[:time_total_cpu]
    assert_in_range 0.01..0.015, machine.metrics[:time_total_wait]
  end
end

class FileWatchTest < UMBaseTest
  def setup
    super
    @root = "/tmp/um_#{SecureRandom.hex}"
    make_tmp_file_tree(@root, {
      'foo.txt': 'foo',
      'bar.txt': 'bar',
      'foo': {
        'baz.txt': 'baz'
      }
    })
  end

  def test_inotify_get_events
    fd = UM.inotify_init
    assert_kind_of Integer, fd
    assert fd > 0

    mask = UM::IN_CREATE | UM::IN_DELETE | UM::IN_CLOSE_WRITE

    assert_raises(Errno::EBADF)   { UM.inotify_add_watch(-1, @root, mask) }
    assert_raises(Errno::EINVAL)  { UM.inotify_add_watch(fd, @root, 0) }
    non_existent = "/tmp/um_#{SecureRandom.hex}"
    assert_raises(Errno::ENOENT)  { UM.inotify_add_watch(fd, non_existent, mask) }

    wd = UM.inotify_add_watch(fd, @root, mask)
    assert_equal 1, wd

    fn = File.join(@root, 'foo.txt')
    IO.write(fn, 'foofoo')

    events = machine.inotify_get_events(fd)
    assert_equal [
      {
        wd: wd,
        mask: UM::IN_CLOSE_WRITE,
        name: 'foo.txt'
      }
    ], events

    fn = File.join(@root, '.bar')
    IO.write(fn, 'barbar')

    events = machine.inotify_get_events(fd)
    assert_equal [
      {
        wd: wd,
        mask: UM::IN_CREATE,
        name: '.bar'
      },
      {
        wd: wd,
        mask: UM::IN_CLOSE_WRITE,
        name: '.bar'
      }
    ], events
  end

  def write_file(fn, data)
    File.open(fn, 'w+') { it.sync = true; it.syswrite('foofoo') }
  end

  def test_file_watch
    events = []
    f = machine.spin do
      mask = UM::IN_CREATE | UM::IN_DELETE | UM::IN_CLOSE_WRITE
      machine.file_watch(@root, mask) do |evt|
        events << evt
      end
    rescue => e
      p e
      p e.backtrace
      exit!
    end

    3.times { machine.snooze }
    assert_equal [], events

    # modify foo.txt
    fn = File.join(@root, 'foo.txt')
    write_file(fn, 'foofoo')
    machine.sleep(0.05)
    assert_equal [
      { mask: UM::IN_CLOSE_WRITE, fn: File.join(@root, 'foo.txt') }
    ], events

    # modify foo/baz.txt
    fn = File.join(@root, 'foo/baz.txt')
    write_file(fn, 'bazbaz')
    machine.sleep(0.05)
    assert_equal [
      { mask: UM::IN_CLOSE_WRITE, fn: File.join(@root, 'foo.txt') },
      { mask: UM::IN_CLOSE_WRITE, fn: File.join(@root, 'foo/baz.txt') }
    ], events

    # create bar dir
    fn = File.join(@root, 'bar')
    FileUtils.mkdir(fn)
    machine.sleep(0.05)
    assert_equal [
      { mask: UM::IN_CLOSE_WRITE, fn: File.join(@root, 'foo.txt') },
      { mask: UM::IN_CLOSE_WRITE, fn: File.join(@root, 'foo/baz.txt') },
      { mask: UM::IN_CREATE | UM::IN_ISDIR, fn: File.join(@root, 'bar') }
    ], events

    # create bar/baz.txt
    fn = File.join(@root, 'bar/baz.txt')
    write_file(fn, 'bazbaz')
    machine.sleep(0.05)
    assert_equal [
      { mask: UM::IN_CLOSE_WRITE, fn: File.join(@root, 'foo.txt') },
      { mask: UM::IN_CLOSE_WRITE, fn: File.join(@root, 'foo/baz.txt') },
      { mask: UM::IN_CREATE | UM::IN_ISDIR, fn: File.join(@root, 'bar') },
      { mask: UM::IN_CREATE, fn: File.join(@root, 'bar/baz.txt') },
      { mask: UM::IN_CLOSE_WRITE, fn: File.join(@root, 'bar/baz.txt') },
    ], events

    # delete foo/baz.txt
    fn = File.join(@root, 'foo/baz.txt')
    FileUtils.rm(fn)
    machine.sleep(0.05)
    assert_equal [
      { mask: UM::IN_CLOSE_WRITE, fn: File.join(@root, 'foo.txt') },
      { mask: UM::IN_CLOSE_WRITE, fn: File.join(@root, 'foo/baz.txt') },
      { mask: UM::IN_CREATE | UM::IN_ISDIR, fn: File.join(@root, 'bar') },
      { mask: UM::IN_CREATE, fn: File.join(@root, 'bar/baz.txt') },
      { mask: UM::IN_CLOSE_WRITE, fn: File.join(@root, 'bar/baz.txt') },
      { mask: UM::IN_DELETE, fn: File.join(@root, 'foo/baz.txt') }
    ], events

    # delete bar
    fn = File.join(@root, 'bar')
    FileUtils.rm_rf(fn)
    machine.sleep(0.05)
    assert_equal [
      { mask: UM::IN_CLOSE_WRITE, fn: File.join(@root, 'foo.txt') },
      { mask: UM::IN_CLOSE_WRITE, fn: File.join(@root, 'foo/baz.txt') },
      { mask: UM::IN_CREATE | UM::IN_ISDIR, fn: File.join(@root, 'bar') },
      { mask: UM::IN_CREATE, fn: File.join(@root, 'bar/baz.txt') },
      { mask: UM::IN_CLOSE_WRITE, fn: File.join(@root, 'bar/baz.txt') },
      { mask: UM::IN_DELETE, fn: File.join(@root, 'foo/baz.txt') },
      { mask: UM::IN_DELETE, fn: File.join(@root, 'bar/baz.txt') },
      { mask: UM::IN_DELETE | UM::IN_ISDIR, fn: File.join(@root, 'bar') }
    ], events

    # recreate bar, bar/baz.txt
    fn = File.join(@root, 'bar')
    FileUtils.mkdir(fn)
    machine.sleep(0.05)
    fn = File.join(@root, 'bar/baz.txt')
    write_file(fn, 'bazbaz')
    machine.sleep(0.05)
    assert_equal [
      { mask: UM::IN_CLOSE_WRITE, fn: File.join(@root, 'foo.txt') },
      { mask: UM::IN_CLOSE_WRITE, fn: File.join(@root, 'foo/baz.txt') },
      { mask: UM::IN_CREATE | UM::IN_ISDIR, fn: File.join(@root, 'bar') },
      { mask: UM::IN_CREATE, fn: File.join(@root, 'bar/baz.txt') },
      { mask: UM::IN_CLOSE_WRITE, fn: File.join(@root, 'bar/baz.txt') },
      { mask: UM::IN_DELETE, fn: File.join(@root, 'foo/baz.txt') },
      { mask: UM::IN_DELETE, fn: File.join(@root, 'bar/baz.txt') },
      { mask: UM::IN_DELETE | UM::IN_ISDIR, fn: File.join(@root, 'bar') },
      { mask: UM::IN_CREATE | UM::IN_ISDIR, fn: File.join(@root, 'bar') },
      { mask: UM::IN_CREATE, fn: File.join(@root, 'bar/baz.txt') },
      { mask: UM::IN_CLOSE_WRITE, fn: File.join(@root, 'bar/baz.txt') },
    ], events

    fn = File.join(@root, 'bar/.dotfile')
    write_file(fn, 'dotdot')
    machine.sleep(0.05)
    assert_equal [
      { mask: UM::IN_CLOSE_WRITE, fn: File.join(@root, 'foo.txt') },
      { mask: UM::IN_CLOSE_WRITE, fn: File.join(@root, 'foo/baz.txt') },
      { mask: UM::IN_CREATE | UM::IN_ISDIR, fn: File.join(@root, 'bar') },
      { mask: UM::IN_CREATE, fn: File.join(@root, 'bar/baz.txt') },
      { mask: UM::IN_CLOSE_WRITE, fn: File.join(@root, 'bar/baz.txt') },
      { mask: UM::IN_DELETE, fn: File.join(@root, 'foo/baz.txt') },
      { mask: UM::IN_DELETE, fn: File.join(@root, 'bar/baz.txt') },
      { mask: UM::IN_DELETE | UM::IN_ISDIR, fn: File.join(@root, 'bar') },
      { mask: UM::IN_CREATE | UM::IN_ISDIR, fn: File.join(@root, 'bar') },
      { mask: UM::IN_CREATE, fn: File.join(@root, 'bar/baz.txt') },
      { mask: UM::IN_CLOSE_WRITE, fn: File.join(@root, 'bar/baz.txt') },
      { mask: UM::IN_CREATE, fn: File.join(@root, 'bar/.dotfile') },
      { mask: UM::IN_CLOSE_WRITE, fn: File.join(@root, 'bar/.dotfile') },
    ], events
  ensure
    machine.schedule(f, UM::Terminate.new)
    machine.join(f)
  end
end

class SetChildSubreaperTest < Minitest::Test
  def test_pr_set_child_subreaper
    r, w = IO.pipe
    UM.pr_set_child_subreaper(true)

    child_pid = fork do
      r2, w2 = IO.pipe
      pid = fork do
        r.close
        w.close
        w2.close
        r2.read
        r2.close
        sleep(0.01)
      ensure
        exit!
      end
      w << pid
      w.close
      r2.close
      w2 << 'done'
      w2.close
    ensure
      exit!
    end
    Process.wait(child_pid)

    w.close
    msg = r.read
    r.close

    refute msg.empty?
    grand_child_pid = msg.to_i
    refute_equal 0, grand_child_pid

    res = Process.wait(grand_child_pid)
    assert_equal grand_child_pid, res
  end
end

class IOMethodTest < UMBaseTest
  def setup
    super
    @rfd, @wfd = UM.pipe
  end

  def teardown
    @conn = nil
    machine.close(@rfd) rescue nil
    machine.close(@wfd) rescue nil
    super
  end

  def test_io_method
    machine.write(@wfd, "foobar")
    machine.close(@wfd)

    conn = machine.io(@rfd)
    assert_kind_of UM::IO, conn

    buf = conn.read(3)
    assert_equal 'foo', buf

    buf = conn.read(-6)
    assert_equal 'bar', buf
    assert conn.eof?

    conn.clear
  end

  def test_io_method_with_block
    machine.write(@wfd, "foobar")
    machine.close(@wfd)

    bufs = []
    conn_obj = nil
    res = machine.io(@rfd) do |s|
      conn_obj = s

      bufs << s.read(3)
      bufs << s.read(-6)

      :foo
    end

    assert_kind_of UM::IO, conn_obj
    assert conn_obj.eof?
    assert_equal ['foo', 'bar'], bufs
    assert_equal :foo, res
  end
end

class ConvenienceMethodsTest < UMBaseTest
  def setup
    super
    @fn = Tempfile.new('uringmachine_test_io_from_file').path
  end

  def test_file_read
    IO.write(@fn, 'foobar' * 321)
    buf = machine.file_read(@fn)
    assert_equal 'foobar' * 321, buf
  end

  def test_file_read_bad_fn
    assert_raises(Errno::ENOENT) { machine.file_read(@fn + '-missing') }
  end

  def test_file_read_portrait
    buf = machine.file_read(File.join(__dir__, 'fixtures/portrait.jpg'))
    refute_nil buf
  end

  def test_fd_read
    r, w = UM.pipe
    machine.write(w, 'foobar' * 321)
    machine.close(w)
    buf = machine.fd_read(r)
    assert_equal 'foobar' * 321, buf
  end

  def test_fd_read_socket_mode_non_socket
    r, w = UM.pipe
    machine.write(w, 'foobar' * 321)
    machine.close(w)
    assert_raises(Errno::ENOTSOCK) { machine.fd_read(r, :socket) }
  end

  def test_fd_read_socket_mode
    r, w = UM.socketpair(UM::AF_UNIX, UM::SOCK_STREAM, 0)
    machine.write(w, 'foobar' * 321)
    machine.close(w)
    buf = machine.fd_read(r, :socket)
    assert_equal 'foobar' * 321, buf
  end

  def test_fd_read_bad_fd
    r, w = UM.pipe
    assert_raises(Errno::EBADF) { machine.fd_read(w) }
  end

  def test_fd_read_bad_mode
    r, w = UM.pipe
    assert_raises(UM::Error) { machine.fd_read(r, :foo) }
  end
end

class TCPHelperMethodsTest < UMBaseTest
  def setup
    super
    @port = assign_port
  end

  def test_tcp_listen
    server_fd = machine.tcp_listen('0.0.0.0', @port)
    assert_kind_of Integer, server_fd

    fd_c = machine.socket(UM::AF_INET, UM::SOCK_STREAM, 0, 0)
    machine.connect(fd_c, '127.0.0.1', @port)

    fd_s = machine.accept(server_fd)
    assert_equal 3, machine.send(fd_s, 'foo', 3, 0)

    buf = +''
    machine.recv(fd_c, buf, 8192, 0)
    assert_equal 'foo', buf
  ensure
    machine.close(fd_s) rescue nil
    machine.close(fd_c) rescue nil
    machine.close(server_fd) rescue nil
  end

  def test_tcp_listen_invalid_args
    assert_raises(TypeError) { machine.tcp_listen('0.0.0.0', :foo) }
    assert_raises(TypeError) { machine.tcp_listen(1234, 5678) }
    assert_raises(ArgumentError) { machine.tcp_listen('::zz', @port) }
  end

  # Connects to the given listening socket with a stdlib socket, and returns the
  # peer address of the accepted connection.
  def tcp_listen_accept_from(server_fd, host)
    client = TCPSocket.new(host, @port)
    fd_s = machine.accept(server_fd)
    assert_equal 3, machine.send(fd_s, 'foo', 3, 0)
    assert_equal 'foo', client.read(3)
    Socket.for_fd(fd_s).tap { it.autoclose = false }.remote_address.ip_address
  ensure
    client&.close
    machine.close(fd_s) rescue nil
  end

  def test_tcp_listen_ipv6
    server_fd = machine.tcp_listen('::1', @port)
    assert_equal '::1', tcp_listen_accept_from(server_fd, '::1')
  ensure
    machine.close(server_fd) rescue nil
  end

  def test_tcp_listen_ipv6_brackets
    server_fd = machine.tcp_listen('[::1]', @port)
    assert_equal '::1', tcp_listen_accept_from(server_fd, '::1')
  ensure
    machine.close(server_fd) rescue nil
  end

  def test_tcp_listen_ipv6_any
    server_fd = machine.tcp_listen('::', @port)
    assert_equal '::1', tcp_listen_accept_from(server_fd, '::1')

    if File.read('/proc/sys/net/ipv6/bindv6only').to_i == 0
      # dual-stack socket: IPv4 clients appear as IPv4-mapped addresses
      assert_equal '::ffff:127.0.0.1', tcp_listen_accept_from(server_fd, '127.0.0.1')
    end
  ensure
    machine.close(server_fd) rescue nil
  end

  def test_tcp_listen_ipv6_closes_socket_on_error
    server_fd = machine.tcp_listen('::1', @port)
    fds_before = Dir.children('/proc/self/fd').size
    assert_raises(Errno::EADDRINUSE) { machine.tcp_listen('::1', @port) }
    machine.sleep(0.01) # let the async close complete
    assert_equal fds_before, Dir.children('/proc/self/fd').size
  ensure
    machine.close(server_fd) rescue nil
  end

  def test_tcp_connect
    server_fd = machine.tcp_listen('0.0.0.0', @port)
    assert_kind_of Integer, server_fd

    fd_c = machine.tcp_connect('127.0.0.1', @port)
    assert_kind_of Integer, fd_c

    fd_s = machine.accept(server_fd)
    assert_equal 3, machine.send(fd_s, 'foo', 3, 0)

    buf = +''
    machine.recv(fd_c, buf, 8192, 0)
    assert_equal 'foo', buf
  ensure
    machine.close(fd_s) rescue nil
    machine.close(fd_c) rescue nil
    machine.close(server_fd) rescue nil
  end

  def test_tcp_connect_invalid_args
    server_fd = machine.tcp_listen('0.0.0.0', @port)

    assert_raises(Errno::ECONNREFUSED) {
      machine.tcp_connect('127.0.0.1', @port + 1)
    }
    assert_raises(TypeError) { machine.tcp_connect('127.0.0.1', :foo) }
    assert_raises(TypeError) { machine.tcp_connect(1234, 5678) }
  ensure
    machine.close(server_fd) if server_fd
  end
end

class SpliceTest < UMBaseTest
  def test_splice
    i1, o1 = UM.pipe
    i2, o2 = UM.pipe
    len = nil

    f = machine.spin do
      len = machine.splice(i1, o2, 1000)
    ensure
      machine.close(o2)
    end

    machine.write(o1, 'foobar')
    buf = +''
    machine.read(i2, buf, 1000)

    assert_equal 'foobar', buf
    assert_equal 6, len
  ensure
    machine.terminate(f)
    machine.join(f)
    [i1, o1, i2, o2].each { machine.close(it) rescue nil }
  end

  def test_splice_bad_args
    fn = "/tmp/um_#{SecureRandom.hex}"
    IO.write(fn, 'foo')
    f1 = machine.open(fn, UM::O_RDWR)
    f2 = machine.open(fn, UM::O_RDWR)
    assert_raises(Errno::EINVAL) { machine.splice(f1, f2, 1000) }

    i1, o1 = UM.pipe
    i2, o2 = UM.pipe
    machine.write(o1, 'foo')

    assert_raises(Errno::EBADF) { machine.splice(i1, o2 + 1, 1000) }
  ensure
    [f1, f2, i1, o1, i2, o2].each { machine.close(it) rescue nil }
  end
end

class TeeTest < UMBaseTest
  def test_tee
    i_src, o_src = UM.pipe
    i_dest1, o_dest1 = UM.pipe
    i_dest2, o_dest2 = UM.pipe

    len1 = len2 = nil

    f = machine.spin do
      len1 = machine.tee(i_src, o_dest1, 1000)
      len2 = machine.splice(i_src, o_dest2, 1000)
    ensure
      machine.close(o_dest1)
      machine.close(o_dest2)
    end

    machine.write(o_src, 'foobar')
    machine.close(o_src)
    result1 = +''
    machine.read(i_dest1, result1, 1000)
    result2 = +''
    machine.read(i_dest2, result2, 1000)

    assert_equal 'foobar', result1
    assert_equal 6, len1

    assert_equal 'foobar', result2
    assert_equal 6, len2
  ensure
    machine.terminate(f)
    machine.join(f)
    [i_src, o_src, i_dest1, o_dest1, i_dest2, o_dest2].each {
      machine.close(it) rescue nil
    }
  end
end

class FsyncTest < UMBaseTest
  def test_fsync
    fn = "/tmp/um_#{SecureRandom.hex}"
    fd = machine.open(fn, UM::O_CREAT | UM::O_WRONLY)

    machine.write(fd, 'foo')
    assert_equal 0, machine.fsync(fd)
  ensure
    machine.close(fd)
    FileUtils.rm(fn) rescue nil
  end

  def test_fsync_bad_args
    assert_raises(Errno::EINVAL) { machine.fsync(1) }
  end
end

class ResolveTest < UMBaseTest
  def test_resolve_ipv4
    ip = machine.resolve('localhost')
    assert_equal ['127.0.0.1'], ip
  end

  def test_resolve_ipv6
    ip = machine.resolve('localhost', :AAAA)
    assert_equal ['::1'], ip
  end

  def test_resolve_unsupported_type
    assert_raises(ArgumentError) { machine.resolve('localhost', :MX) }
    # the resolver still works afterwards
    assert_equal ['127.0.0.1'], machine.resolve('localhost', :A)
  end
end
