const extension = globalThis.browser ?? globalThis.chrome;
const form = document.querySelector("form");
const field = document.querySelector("#pairing");
const status = document.querySelector("#status");
const disconnect = document.querySelector("#disconnect");

async function refresh() {
    const { pairing } = await extension.storage.local.get("pairing");
    form.hidden = Boolean(pairing);
    form.style.display = pairing ? "none" : "";
    disconnect.hidden = !pairing;
    status.textContent = pairing ? "Pairing code saved. Open Network Lab and browse normally."
                                 : "Copy the pairing code from Network Lab.";
}

form.addEventListener("submit", async event => {
    event.preventDefault();
    const pairing = field.value.trim();
    if (!/^[A-Za-z0-9+/]{43}=$/.test(pairing)) {
        status.textContent = "Paste the complete pairing code from Network Lab.";
        return;
    }
    await extension.storage.local.set({ pairing });
    field.value = "";
    await refresh();
});
disconnect.addEventListener("click", async () => {
    await extension.storage.local.remove("pairing");
    await refresh();
});
void refresh();
