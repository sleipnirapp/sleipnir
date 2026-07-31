import "./style.css";
import { invoke, listen, runtimeInfo } from "@sleipnir/runtime";

interface GreetResponse {
  message: string;
}

const app = document.querySelector<HTMLDivElement>("#app")!;

app.innerHTML = `
  <main style="font-family: system-ui, sans-serif; max-width: 32rem; margin: 3rem auto; padding: 0 1rem;">
    <h1 style="margin-bottom: 0.25rem;">Sleipnir</h1>
    <p style="color: #666; margin-top: 0;">
      A simple, predictable, low-magic desktop framework powered by Odin.
    </p>

    <div style="margin: 1.5rem 0;">
      <input id="name" type="text" placeholder="Your name" value="Marcos"
             style="padding: 0.5rem; font-size: 1rem;" />
      <button id="call" style="padding: 0.5rem 1rem; font-size: 1rem;">Call Odin</button>
    </div>

    <p><strong>Response:</strong> <span id="response">—</span></p>
    <p><strong>counter:tick:</strong> <span id="counter">—</span></p>
    <p><strong>Mode:</strong> <span id="mode"></span></p>
  </main>
`;

const nameInput = app.querySelector<HTMLInputElement>("#name")!;
const responseEl = app.querySelector<HTMLSpanElement>("#response")!;
const counterEl = app.querySelector<HTMLSpanElement>("#counter")!;
const modeEl = app.querySelector<HTMLSpanElement>("#mode")!;

// Read the runtime facts over the handshake (ticket 07/08) rather than sniffing
// the URL: the runtime is the source of truth for which assets it is serving.
runtimeInfo()
  .then((info) => {
    modeEl.textContent = `${info.mode} — ${info.platform}, runtime ${info.runtimeVersion}`;
  })
  .catch((err) => {
    modeEl.textContent = `unavailable (${err instanceof Error ? err.message : String(err)})`;
  });

app.querySelector<HTMLButtonElement>("#call")!.addEventListener("click", async () => {
  try {
    const result = await invoke<GreetResponse>("greet", { name: nameInput.value });
    responseEl.textContent = result.message;
  } catch (err) {
    responseEl.textContent = `Error: ${err instanceof Error ? err.message : String(err)}`;
  }
});

listen<{ count: number }>("counter:tick", (payload) => {
  counterEl.textContent = String(payload.count);
});
