package harness

// Main-thread event loop. Blocking I/O (tools, MCP requests) runs on worker
// threads; completions come back through a queue and their continuations run
// on the main thread, which is the only thread that touches kernel state,
// SQLite, or a JS runtime. Guest JS never blocks: host calls return Promises
// that are settled from these continuations.

import "base:runtime"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

Result :: struct {
	ok:   bool,
	json: string, // result value as JSON (ok) or an error message (!ok)
}

Done_Proc :: proc(user: rawptr, r: Result)

Cont :: struct {
	fn:   Done_Proc,
	user: rawptr,
}

Completion :: struct {
	cont:   Cont,
	result: Result,
	job:    ^Job,
}

Completion_Queue :: struct {
	mu:    sync.Mutex,
	cond:  sync.Cond,
	items: [dynamic]Completion,
}

Job_Proc :: proc(job: ^Job) -> Result

Job :: struct {
	k:      ^Kernel,
	run:    Job_Proc,
	data:   rawptr,
	cont:   Cont,
	thread: ^thread.Thread,
}

// Queues a continuation to run on the main thread at the next pump tick.
// Safe to call from any thread. `r.json` is copied; the copy is only valid
// for the duration of the continuation.
complete :: proc(k: ^Kernel, cont: Cont, r: Result) {
	q := &k.queue
	r := r
	r.json = strings.clone(r.json, runtime.heap_allocator())
	sync.mutex_lock(&q.mu)
	append(&q.items, Completion{cont = cont, result = r})
	sync.mutex_unlock(&q.mu)
	sync.cond_signal(&q.cond)
}

// Runs `run(job)` on a worker thread; `cont` receives its Result on the
// main thread.
spawn_job :: proc(k: ^Kernel, run: Job_Proc, data: rawptr, cont: Cont) {
	job := new(Job)
	job^ = Job{k = k, run = run, data = data, cont = cont}
	k.inflight += 1
	worker :: proc(job: ^Job) {
		// Workers allocate from their own thread-local temp arena; only the
		// result string survives (cloned to the heap, freed by the pump).
		// default_context() must be evaluated on this thread: it captures the
		// address of the thread-local temp arena.
		context = runtime.default_context()
		context.allocator = context.temp_allocator
		r := job.run(job)
		r.json = strings.clone(r.json, runtime.heap_allocator())
		free_all(context.temp_allocator)
		q := &job.k.queue
		sync.mutex_lock(&q.mu)
		append(&q.items, Completion{cont = job.cont, result = r, job = job})
		sync.mutex_unlock(&q.mu)
		sync.cond_signal(&q.cond)
	}
	job.thread = thread.create_and_start_with_poly_data(job, worker)
}

// Pumps until `done^` is true. Returns false if nothing can make progress
// (no jobs in flight, no completions queued, no JS jobs pending), which
// means the awaited operation can never settle.
pump_until :: proc(k: ^Kernel, done: ^bool) -> bool {
	q := &k.queue
	for {
		if k.pump_hook != nil {
			k.pump_hook(k) // drain JS microtasks, reap dead isolates, enforce deadlines
		}
		if k.tick_hook != nil do k.tick_hook(k)
		if done^ {
			return true
		}
		sync.mutex_lock(&q.mu)
		if len(q.items) == 0 {
			if k.inflight == 0 && !(k.pending_js != nil && k.pending_js(k)) {
				sync.mutex_unlock(&q.mu)
				return false
			}
			sync.cond_wait_with_timeout(&q.cond, &q.mu, 50 * time.Millisecond)
		}
		items := q.items[:]
		batch := make([]Completion, len(items), context.temp_allocator)
		copy(batch, items)
		clear(&q.items)
		sync.mutex_unlock(&q.mu)

		for c in batch {
			if c.job != nil {
				thread.join(c.job.thread)
				thread.destroy(c.job.thread)
				free(c.job)
				k.inflight -= 1
			}
			if c.cont.fn != nil {
				c.cont.fn(c.cont.user, c.result)
			}
			delete(c.result.json, runtime.heap_allocator())
		}
	}
}
