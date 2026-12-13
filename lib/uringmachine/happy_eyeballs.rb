# frozen_string_literal: true

require 'socket'

class UringMachine
  # Establishes a TCP connection to a host given by name, using the Happy
  # Eyeballs Version 2 algorithm (RFC 8305):
  #
  # - AAAA and A queries are started at the same time (AAAA first). Connection
  #   attempts start as soon as the AAAA answer arrives. If the A answer arrives
  #   first, they start after the AAAA answer, or after the resolution delay,
  #   whichever comes first.
  # - Addresses are tried alternating between IPv6 and IPv4, starting with
  #   IPv6. Addresses arriving later are added to the list.
  # - A new connection attempt is started each time the connection attempt
  #   delay expires, or as soon as the last attempt fails, while earlier
  #   attempts keep going.
  # - The first attempt to succeed wins. All other attempts are cancelled and
  #   their sockets closed.
  #
  # The resolver used is UringMachine's own DNS resolver (see #resolve), which
  # does not consult /etc/hosts.
  class HappyEyeballs
    # RFC 8305, section 3: recommended value 50ms.
    RESOLUTION_DELAY = 0.05

    # RFC 8305, section 5: recommended value 250ms.
    CONNECTION_ATTEMPT_DELAY = 0.25

    # Raised internally when the current delay expires.
    class DelayExpired < StandardError; end

    # @param machine [UringMachine] machine
    # @param host [String] hostname
    # @param port [Integer] TCP port
    # @param resolution_delay [Number] resolution delay in seconds
    # @param connection_attempt_delay [Number] connection attempt delay in
    #   seconds
    # @param resolver [#call, nil] callable taking a hostname and a record type
    #   (:A or :AAAA) and returning an array of addresses. Defaults to
    #   machine.resolve.
    def initialize(
      machine, host, port,
      resolution_delay: RESOLUTION_DELAY,
      connection_attempt_delay: CONNECTION_ATTEMPT_DELAY,
      resolver: nil
    )
      @machine = machine
      @host = host
      @port = port
      @resolution_delay = resolution_delay
      @connection_attempt_delay = connection_attempt_delay
      @resolver = resolver || ->(h, type) { machine.resolve(h, type) }
    end

    # Connects to the host, returning the fd of the connected socket.
    #
    # @return [Integer] socket fd
    # @raise [SystemCallError] error of the last failed connection attempt
    # @raise [SocketError] if no address could be found for the host
    def connect
      @events = UM::Queue.new
      @addrs = { UM::AF_INET6 => [], UM::AF_INET => [] }
      @seen = {}
      @pending_resolutions = 2
      @resolution_error = nil
      @attempts = {}         # fd => attempt fiber
      @last_family = nil
      @last_error = nil
      @started = false       # whether connection attempts have started
      @attempt_due = false   # whether the next attempt may start right away
      @deadline = nil        # monotonic time at which the current delay expires

      start_resolution(:AAAA, UM::AF_INET6)
      start_resolution(:A, UM::AF_INET)

      while true
        raise_failure if failed?

        case (event = next_event)
        in [:connected, fd]
          @attempts.delete(fd)
          return fd
        in [:failed, fd, error]
          @attempts.delete(fd)
          @machine.close(fd)
          @last_error = error
          @attempt_due = true
          start_next_attempt
        in [:resolved, family, addrs, error]
          handle_resolution(family, addrs, error)
        in [:delay_expired]
          @deadline = nil
          if @started
            @attempt_due = true
            start_next_attempt
          else
            start_connecting
          end
        end
      end
    ensure
      cleanup
    end

    private

    # @param type [Symbol] DNS record type
    # @param family [Integer] address family
    # @return [void]
    def start_resolution(type, family)
      @machine.spin do
        addrs = @resolver.(@host, type)
        @machine.push(@events, [:resolved, family, addrs, nil])
      rescue StandardError => e
        @machine.push(@events, [:resolved, family, [], e])
      end
    end

    # @param family [Integer] address family
    # @param addrs [Array<String>] resolved addresses
    # @param error [Exception, nil] resolution error
    # @return [void]
    def handle_resolution(family, addrs, error)
      @pending_resolutions -= 1
      @resolution_error ||= error
      addrs.each do
        next if @seen[it]

        @seen[it] = true
        @addrs[family] << it
      end

      if @started
        start_next_attempt
      elsif family == UM::AF_INET6 || @pending_resolutions == 0
        start_connecting
      elsif !addrs.empty?
        # A answer arrived before the AAAA answer: wait a bit for the latter.
        @deadline = now + @resolution_delay
      end
    end

    # @return [void]
    def start_connecting
      @started = true
      @attempt_due = true
      @deadline = nil
      start_next_attempt
    end

    # Starts a connection attempt to the next address, if an attempt is due
    # and an address is available.
    #
    # @return [void]
    def start_next_attempt
      while @attempt_due
        addr, family = next_address
        return if !addr

        begin
          fd = @machine.socket(family, UM::SOCK_STREAM, 0, 0)
        rescue SystemCallError => e
          # e.g. EAFNOSUPPORT when IPv6 is disabled
          @last_error = e
          next
        end

        @attempt_due = false
        @attempts[fd] = @machine.spin { attempt(fd, addr) }
        @deadline = now + @connection_attempt_delay
      end
    end

    # Returns the next address to try, alternating between address families,
    # starting with IPv6.
    #
    # @return [Array(String, Integer), nil] address and family
    def next_address
      order = @last_family == UM::AF_INET6 ? [UM::AF_INET, UM::AF_INET6] : [UM::AF_INET6, UM::AF_INET]
      family = order.find { !@addrs[it].empty? }
      return nil if !family

      @last_family = family
      [@addrs[family].shift, family]
    end

    # Runs a connection attempt, reporting its outcome as an event.
    #
    # @param fd [Integer] socket fd
    # @param addr [String] address
    # @return [void]
    def attempt(fd, addr)
      @machine.connect(fd, addr, @port)
      @machine.push(@events, [:connected, fd])
    rescue SystemCallError => e
      @machine.push(@events, [:failed, fd, e])
    end

    # Returns the next event, waiting at most until the current delay expires.
    #
    # @return [Array] event
    def next_event
      return @machine.shift(@events) if !@deadline

      remaining = @deadline - now
      return [:delay_expired] if remaining <= 0

      @machine.timeout(remaining, DelayExpired) { @machine.shift(@events) }
    rescue DelayExpired
      [:delay_expired]
    end

    # @return [bool] whether all addresses have been tried without success
    def failed?
      @pending_resolutions == 0 && @attempts.empty? &&
        @addrs.values.all?(&:empty?)
    end

    # @return [void]
    def raise_failure
      raise @last_error if @last_error

      msg = "#{@host}: no address found"
      msg += " (#{@resolution_error.message})" if @resolution_error
      raise SocketError, msg
    end

    # Cancels pending connection attempts and closes their sockets. Attempts are
    # cancelled with io_uring cancellation rather than #terminate, since an
    # attempt fiber may already be scheduled with the result of its connect.
    # Resolution fibers are left to finish on their own: their results go to the
    # event queue, which is no longer read.
    #
    # @return [void]
    def cleanup
      return if !@attempts || @attempts.empty?

      @attempts.each_key { @machine.cancel_fd_async(it) }
      @machine.await(@attempts.values)
      @attempts.each_key { @machine.close(it) }
      @attempts.clear
    end

    # @return [Float] monotonic time
    def now
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end
  end
end
