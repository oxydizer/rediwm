# Live config and state writes

* Keep config file reads, validation, staging, and publication on `disk.zig`.
  A task owns its arguments; do not hand the worker live objects or views into
  an IPC request, Settings panel, or active configuration. The event loop
  applies results, sends replies, and re-resolves objects from stable IDs.
* Ordinary saves and config reloads run in one queue. Use an exclusive lease
  for a staged hardware transaction that has to return to the event loop
  before publishing. Release the lease on every completion or enqueue failure.
  A worker task's cleanup runs on the worker, including when dispatch ends.
* An IPC save completes after the write and any main-thread apply. A disk
  error must not be reported as success. Do not wait for disk from a frame,
  input callback, IPC handler, or event-loop idle callback.
* Keep one-time startup loads and shutdown drains outside live dispatch.
  Named layout operations have their own ordered worker and the greeter
  appearance writer has its own handoff checkpoint.
