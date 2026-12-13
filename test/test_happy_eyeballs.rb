# frozen_string_literal: true

require_relative 'helper'
require 'socket'

class HappyEyeballsTest < UMBaseTest
  def setup
    super
    @servers = []
    @sockets = []
  end

  def teardown
    @sockets.each { machine.close(it) rescue nil }
    @servers.each { it.close rescue nil }
    super
  end

  # Returns a port with listeners on ::1 and/or 127.0.0.1.
  def listen(v6: true, v4: true)
    10.times do
      servers = []
      port = 0
      if v6
        servers << TCPServer.new('::1', port)
        port = servers.last.addr[1]
      end
      if v4
        servers << TCPServer.new('127.0.0.1', port)
        port = servers.last.addr[1]
      end
      @servers.concat(servers)
      return port
    rescue Errno::EADDRINUSE
      servers.each(&:close)
    end
    raise 'could not find a free port'
  end

  # Returns a port on ::1 where connection attempts hang: the listening
  # socket's accept queue is full, so further SYNs are dropped.
  def blackhole_v6(port = 0)
    server = Socket.new(:INET6, :STREAM)
    server.bind(Addrinfo.tcp('::1', port))
    server.listen(0)
    port = server.local_address.ip_port
    @servers << server
    2.times do
      client = Socket.new(:INET6, :STREAM)
      client.connect_nonblock(Addrinfo.tcp('::1', port), exception: false)
      @servers << client
    end
    machine.sleep(0.05)
    port
  end

  def connect(port, resolver, **opts)
    fd = UM::HappyEyeballs.new(machine, 'example.test', port, resolver:, **opts).connect
    @sockets << fd
    fd
  end

  def peer_address(fd)
    sock = Socket.for_fd(fd)
    sock.autoclose = false
    sock.remote_address.ip_address
  end

  def open_fd_count
    Dir.children('/proc/self/fd').size
  end

  def elapsed
    t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    yield
    Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0
  end

  BOTH = ->(_, type) { type == :AAAA ? ['::1'] : ['127.0.0.1'] }

  def test_prefers_ipv6
    port = listen
    fd = connect(port, BOTH)
    assert_equal '::1', peer_address(fd)
  end

  def test_ipv4_only
    port = listen(v6: false)
    fd = connect(port, ->(_, type) { type == :AAAA ? [] : ['127.0.0.1'] })
    assert_equal '127.0.0.1', peer_address(fd)
  end

  def test_ipv6_only
    port = listen(v4: false)
    fd = connect(port, ->(_, type) { type == :AAAA ? ['::1'] : [] })
    assert_equal '::1', peer_address(fd)
  end

  def test_falls_back_immediately_when_ipv6_refused
    port = listen(v6: false)
    fd = nil
    t = elapsed { fd = connect(port, BOTH, connection_attempt_delay: 1) }
    assert_equal '127.0.0.1', peer_address(fd)
    assert_operator t, :<, 0.5
  end

  def test_falls_back_after_attempt_delay_when_ipv6_hangs
    port = blackhole_v6
    @servers << TCPServer.new('127.0.0.1', port)

    fds_before = open_fd_count
    fd = nil
    t = elapsed { fd = connect(port, BOTH, connection_attempt_delay: 0.1) }
    assert_equal '127.0.0.1', peer_address(fd)
    assert_operator t, :>=, 0.1
    assert_operator t, :<, 1

    # the hanging IPv6 attempt was cancelled and its socket closed
    assert_equal fds_before + 1, open_fd_count
    assert_equal 0, machine.metrics[:ops_pending]
  end

  def test_waits_for_aaaa_within_resolution_delay
    port = listen
    resolver = ->(_, type) {
      next ['127.0.0.1'] if type == :A

      machine.sleep(0.02)
      ['::1']
    }
    fd = connect(port, resolver, resolution_delay: 0.2)
    assert_equal '::1', peer_address(fd)
  end

  def test_does_not_wait_for_aaaa_beyond_resolution_delay
    port = listen
    resolver = ->(_, type) {
      next ['127.0.0.1'] if type == :A

      machine.sleep(0.3)
      ['::1']
    }
    fd = nil
    t = elapsed { fd = connect(port, resolver, resolution_delay: 0.02) }
    assert_equal '127.0.0.1', peer_address(fd)
    assert_operator t, :<, 0.3
  end

  def test_uses_addresses_arriving_later
    port = blackhole_v6
    @servers << TCPServer.new('127.0.0.1', port)
    resolver = ->(_, type) {
      next ['::1'] if type == :AAAA

      machine.sleep(0.1)
      ['127.0.0.1']
    }
    fd = connect(port, resolver, connection_attempt_delay: 0.02)
    assert_equal '127.0.0.1', peer_address(fd)
  end

  def test_alternates_address_families
    port = listen(v6: false)
    attempted = []
    resolver = ->(_, type) {
      type == :AAAA ? ['::2', '::3'] : ['127.0.0.2', '127.0.0.1']
    }
    he = UM::HappyEyeballs.new(machine, 'example.test', port, resolver:, connection_attempt_delay: 0.02)
    he.define_singleton_method(:next_address) do
      super().tap { attempted << it.first if it }
    end
    @sockets << he.connect
    # ::2 and ::3 are not on loopback, and 127.0.0.2 refuses the connection
    assert_equal ['::2', '127.0.0.2', '::3', '127.0.0.1'], attempted
  end

  def test_raises_last_error_when_all_attempts_fail
    port = assign_port
    assert_raises(Errno::ECONNREFUSED) { connect(port, BOTH) }
    assert_equal 0, machine.metrics[:ops_pending]
  end

  def test_raises_socket_error_when_no_address_found
    e = assert_raises(SocketError) { connect(1234, ->(*) { [] }) }
    assert_equal 'example.test: no address found', e.message
  end

  def test_includes_resolution_error
    e = assert_raises(SocketError) { connect(1234, ->(*) { raise 'boom' }) }
    assert_equal 'example.test: no address found (boom)', e.message
  end

  def test_uses_addresses_of_one_family_when_other_fails_to_resolve
    port = listen(v6: false)
    resolver = ->(_, type) {
      raise 'boom' if type == :AAAA

      ['127.0.0.1']
    }
    fd = connect(port, resolver)
    assert_equal '127.0.0.1', peer_address(fd)
  end
end
