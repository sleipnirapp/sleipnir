// The background-task facade (ticket S2, docs/tasks.md). Hand-written (not
// generated) because it filters the shared `sleipnir:task:*` lifecycle events by
// taskId and shapes them into per-task subscriptions — logic the mechanical wrapper
// generator does not express. It rides the same `invoke`/`listen` primitives and the
// reserved task-control commands the runtime routes specially.

import { invoke } from "./invoke.ts";
import { listen } from "./events.ts";

/** A background task's identity and current status. */
export interface Task {
  id: string;
  name: string;
  status: "pending" | "running" | "completed" | "failed" | "cancelled";
}

/** A progress report emitted by a running task. */
export interface TaskProgress {
  taskId: string;
  current: number;
  total: number;
  message: string;
}

/** A task failure, as delivered on the `failed` event. */
export interface TaskError {
  code: string;
  message: string;
  details?: unknown;
}

export const tasks = {
  /** Start a registered Odin task with its typed request; resolves to the Task. */
  start(name: string, request?: unknown): Promise<Task> {
    return invoke<Task>("sleipnir:task:start", { name, request });
  },
  get(taskId: string): Promise<Task> {
    return invoke<Task>("sleipnir:task:get", { taskId });
  },
  list(): Promise<Task[]> {
    return invoke<{ tasks: Task[] }>("sleipnir:task:list").then((r) => r.tasks ?? []);
  },
  cancel(taskId: string): Promise<Task> {
    return invoke<Task>("sleipnir:task:cancel", { taskId });
  },

  onStarted(handler: (task: Task) => void): () => void {
    return listen<Task>("sleipnir:task:started", handler);
  },
  onProgress(taskId: string, handler: (progress: TaskProgress) => void): () => void {
    return listen<TaskProgress>("sleipnir:task:progress", (p) => {
      if (p.taskId === taskId) handler(p);
    });
  },
  onCompleted<TResult = unknown>(taskId: string, handler: (result: TResult) => void): () => void {
    return listen<{ taskId: string; result: TResult }>("sleipnir:task:completed", (e) => {
      if (e.taskId === taskId) handler(e.result);
    });
  },
  onFailed(taskId: string, handler: (error: TaskError) => void): () => void {
    return listen<{ taskId: string; error: TaskError }>("sleipnir:task:failed", (e) => {
      if (e.taskId === taskId) handler(e.error);
    });
  },
  onCancelled(taskId: string, handler: (task: Task) => void): () => void {
    return listen<Task>("sleipnir:task:cancelled", (e) => {
      if (e.id === taskId) handler(e);
    });
  },
};
