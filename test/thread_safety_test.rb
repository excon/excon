# frozen_string_literal: true

require_relative 'test_helper'
require_relative 'support/fiber_scheduler'

class ThreadSafeSocketsOptionTest < Minitest::Test
  def test_thread_safe_sockets_defaults_to_true
    connection = Excon.new('http://foo.com')

    assert_equal true, connection.data[:thread_safe_sockets]
  end

  def test_thread_safe_sockets_can_be_set_false
    connection = Excon.new('http://foo.com', thread_safe_sockets: false)

    assert_equal false, connection.data[:thread_safe_sockets]
  end
end

# thread_safety.ru answers GET /id/<id>/wait/<seconds> with <id> after
# sleeping <seconds>.
class ThreadSafetyTest < Minitest::Test
  include TestServer

  test_server :webrick, 'thread_safety.ru'

  def test_concurrent_requests_on_one_connection_each_get_their_own_response
    connection = Excon.new('http://127.0.0.1:9292')

    # the slower request is in flight before the faster one starts, so a shared
    # socket would be reused (rather than both threads opening their own) and
    # the faster one finishes while the slower one is still waiting
    long_thread = Thread.new { connection.request(method: 'GET', path: '/id/1/wait/2').body }
    sleep 0.5
    short_thread = Thread.new { connection.request(method: 'GET', path: '/id/2/wait/1').body }

    assert_equal '1', long_thread.value
    assert_equal '2', short_thread.value
  end

  def test_fibers_on_a_thread_use_its_socket
    connection = Excon.new('http://127.0.0.1:9292')
    thread_socket = connection.send(:socket)
    fiber_socket = Fiber.new { connection.send(:socket) }.resume

    assert thread_socket.equal?(fiber_socket), 'expected the fiber to use its thread\'s socket'
  end
end

# Fibers on one thread take turns under a fiber scheduler (as with Async), so
# they share a connection the way threads do.
#
# thread_safety.ru answers GET /id/<id>/wait/<seconds> with <id> after
# sleeping <seconds>.
class FiberSafetyTest < Minitest::Test
  include TestServer

  test_server :webrick, 'thread_safety.ru'

  def test_concurrent_requests_from_fibers_on_one_connection_each_get_their_own_response
    # a short read_timeout, as a shared socket can leave a request waiting
    # for a response another fiber already read: without per-fiber sockets
    # this fails with Excon::Error::Timeout, before the assertions below
    connection = Excon.new('http://127.0.0.1:9292', persistent: true, read_timeout: 3)
    long_body = short_body = nil

    FiberScheduler.new.run_in_thread do
      # leaves a socket open for the fibers to reuse
      connection.request(method: 'GET', path: '/id/0/wait/0')

      # the slower request is waiting for its response when the faster one
      # starts, so a shared socket would be reused by both
      Fiber.schedule { long_body = connection.request(method: 'GET', path: '/id/1/wait/1').body }
      Fiber.schedule { short_body = connection.request(method: 'GET', path: '/id/2/wait/0').body }
    end

    assert_equal '1', long_body
    assert_equal '2', short_body
  end

  def test_fibers_taking_turns_on_one_connection_reuse_one_socket
    sockets = []
    connection = Excon.new('http://127.0.0.1:9292', persistent: true, middlewares: middlewares(sockets))

    FiberScheduler.new.run_in_thread do
      Fiber.schedule { connection.request(method: 'GET', path: '/id/1/wait/0') }
      Fiber.scheduler.run_waiting_fibers # the first fiber finishes before the second starts
      Fiber.schedule { connection.request(method: 'GET', path: '/id/2/wait/0') }
    end

    assert_equal 2, sockets.size
    assert sockets[0].equal?(sockets[1]), 'expected the second fiber to reuse the first one\'s socket'
  end

  def test_fibers_that_overlapped_on_one_connection_leave_one_socket_open
    sockets = []
    connection = Excon.new('http://127.0.0.1:9292', persistent: true, middlewares: middlewares(sockets))

    FiberScheduler.new.run_in_thread do
      Fiber.schedule { connection.request(method: 'GET', path: '/id/1/wait/1') }
      Fiber.schedule { connection.request(method: 'GET', path: '/id/2/wait/0') }
    end

    # each fiber had its own socket; the first one back is kept for the next
    # request and the other is closed
    assert_equal 2, sockets.uniq(&:object_id).size
    assert_equal [false, true], sockets.map { |socket| socket.instance_variable_get(:@socket).closed? }.sort_by(&:to_s)
  end

  def test_blocking_fibers_under_a_scheduler_keep_their_threads_socket
    connection = Excon.new('http://127.0.0.1:9292')
    root_socket = blocking_socket = nil

    # blocking fibers run until they finish, even with a scheduler set, so
    # they can't overlap on a socket and keep reusing the thread's
    FiberScheduler.new.run_in_thread do
      root_socket = connection.send(:socket)
      Fiber.schedule { blocking_socket = Fiber.blocking { connection.send(:socket) } }
    end

    assert root_socket.equal?(blocking_socket), 'expected both blocking fibers to use the same socket'
  end

  private

  def middlewares(sockets)
    recorder = Class.new(Excon::Middleware::Base) do
      define_method(:response_call) do |datum|
        sockets << datum[:connection].send(:socket)
        super(datum)
      end
    end
    [recorder] + Excon.defaults[:middlewares]
  end
end

# Threads sharing a connection all go through its one socket-cache map. On
# JRuby that map (a java.util.WeakHashMap) is not safe to update from several
# threads at once, so Connection#sockets must never let two threads in at once.
class SocketCacheLockingTest < Minitest::Test
  # Stands in for the connection's map: each read or write pauses so threads
  # overlap if nothing stops them, and the most threads seen inside at once
  # is kept in max_concurrent.
  class OverlapDetectingMap
    attr_reader :max_concurrent

    def initialize
      @entries = {}.compare_by_identity
      @inside = 0
      @max_concurrent = 0
      @counter = Mutex.new
    end

    def [](key)
      track { @entries[key] }
    end

    def []=(key, value)
      track { @entries[key] = value }
    end

    private

    def track
      @counter.synchronize do
        @inside += 1
        @max_concurrent = [@max_concurrent, @inside].max
      end
      sleep 0.01
      yield
    ensure
      @counter.synchronize { @inside -= 1 }
    end
  end

  def test_threads_never_use_the_socket_cache_map_at_the_same_time
    connection = Excon.new('http://127.0.0.1:9292')
    map = OverlapDetectingMap.new
    connection.instance_variable_set(:@_excon_sockets, map)

    threads = Array.new(5) { Thread.new { connection.send(:sockets) } }
    threads.each(&:join)

    assert_equal 1, map.max_concurrent
  end
end
