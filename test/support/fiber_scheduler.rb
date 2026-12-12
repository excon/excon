# frozen_string_literal: true

# A test fiber scheduler that interleaves fibers waiting on sockets, as Async
# does, and records which hooks Ruby calls.
class FiberScheduler
  attr_reader :calls

  Waiter = Struct.new(:fiber, :io, :events, :deadline)

  def initialize
    @calls = []
    @waiting_fibers = []
  end

  # Runs the block in a scheduled fiber on a new thread and returns its value
  # (or raises its error).
  def run_in_fiber
    thread = Thread.new do
      Thread.current.report_on_exception = false
      Fiber.set_scheduler(self)
      result = nil
      Fiber.schedule { result = yield }
      run_waiting_fibers
      result
    end
    thread.value
  end

  # Runs the block in a new thread, then runs the fibers it scheduled to the
  # end. Raises the first error from the block or a fiber.
  def run_in_thread
    thread = Thread.new do
      Thread.current.report_on_exception = false
      Fiber.set_scheduler(self)
      yield
      run_waiting_fibers
    end
    thread.join
  end

  def run_waiting_fibers
    until @waiting_fibers.empty?
      readable, writable = IO.select(waiting_ios(IO::READABLE), waiting_ios(IO::WRITABLE), nil, select_timeout)
      resume_ready(readable, writable)
    end
  end

  # Ruby calls this when the thread ends, so it runs any fibers still
  # waiting.
  def close
    run_waiting_fibers
  end

  # Like Async's, returns false when the timeout is reached.
  def io_wait(io, events, timeout)
    @calls << :io_wait
    @waiting_fibers << Waiter.new(Fiber.current, io, events, timeout && (now + timeout))
    Fiber.yield
  end

  def io_select(readers, writers, errors, timeout)
    @calls << :io_select
    Fiber.blocking { IO.select(readers, writers, errors, timeout) }
  end

  def kernel_sleep(duration = nil)
    Fiber.blocking { duration ? sleep(duration) : sleep }
  end

  def block(blocker, _timeout = nil)
    raise NotImplementedError, "FiberScheduler can't block on #{blocker.inspect}"
  end

  def unblock(_blocker, _fiber); end

  # Ruby 4.0+ calls this to interrupt a blocked fiber (as when another thread
  # closes an IO it waits on), which these tests don't do; 4.1 requires it.
  def fiber_interrupt(_fiber, exception)
    raise NotImplementedError, "FiberScheduler can't interrupt a fiber with #{exception.inspect}"
  end

  def fiber(&)
    Fiber.new(blocking: false, &).tap(&:resume)
  end

  private

  # Resume ready fibers, most recent first (a real scheduler would promise no
  # order).
  def resume_ready(readable, writable)
    # Loop over a copy of waiting fibers since a resumed fiber may wait again
    # and re-add itself.
    @waiting_fibers.dup.reverse_each do |waiter|
      ready = waiter.events & (ready_events(waiter.io, readable, IO::READABLE) | ready_events(waiter.io, writable, IO::WRITABLE))
      if ready.positive?
        resume(waiter, ready)
      elsif waiter.deadline && now >= waiter.deadline
        resume(waiter, false)
      end
    end
  end

  def waiting_ios(event)
    @waiting_fibers.filter_map { |waiter| waiter.io if waiter.events.anybits?(event) }
  end

  def ready_events(io, ready_ios, event)
    ready_ios&.include?(io) ? event : 0
  end

  def select_timeout
    deadline = @waiting_fibers.filter_map(&:deadline).min
    [deadline - now, 0].max if deadline
  end

  def resume(waiter, result)
    @waiting_fibers.delete(waiter)
    waiter.fiber.resume(result)
  end

  def now
    Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end
end
