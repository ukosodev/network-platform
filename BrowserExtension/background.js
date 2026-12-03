const extension = globalThis.browser ?? globalThis.chrome;
const browserName = /Chrome\//.test(navigator.userAgent) ? "Chrome" : "Safari";
const endpoint = "http://127.0.0.1:49783/browser-traffic";
const encoder = new TextEncoder();
const context = encoder.encode("network-lab-browser-v1");
const filter = { urls: ["http://*/*", "https://*/*"] };
const pending = [];
let sending = false;

function capture(details, failed) {
    if (details.tabId < 0 || details.url.startsWith("http://127.0.0.1:49783/") ||
        details.url.length > 4096 || pending.length >= 96) return;
    pending.push({
        browser: browserName,
        method: details.method,
        url: details.url,
        status: details.statusCode > 0 ? details.statusCode : null,
        time: details.timeStamp,
        failed
    });
    if (!sending) void send();
}

async function send() {
    sending = true;
    try {
        const { pairing } = await extension.storage.local.get("pairing");
        if (!pairing) return;
        const raw = Uint8Array.from(atob(pairing), character => character.charCodeAt(0));
        const key = await crypto.subtle.importKey("raw", raw, "AES-GCM", false, ["encrypt"]);
        while (pending.length) {
            const batch = pending.splice(0, 8).filter(event => Date.now() - event.time < 10000);
            if (!batch.length) continue;
            const nonce = crypto.getRandomValues(new Uint8Array(12));
            const sealed = new Uint8Array(await crypto.subtle.encrypt(
                { name: "AES-GCM", iv: nonce, additionalData: context }, key, encoder.encode(JSON.stringify(batch))
            ));
            const envelope = new Uint8Array(12 + sealed.length);
            envelope.set(nonce);
            envelope.set(sealed, 12);
            const parts = [];
            for (let offset = 0; offset < envelope.length; offset += 4096) {
                parts.push(String.fromCharCode(...envelope.subarray(offset, offset + 4096)));
            }
            const cancellation = new AbortController();
            const timeout = setTimeout(() => cancellation.abort(), 1500);
            try {
                await fetch(endpoint, { method: "POST", mode: "no-cors", credentials: "omit", redirect: "error",
                    body: btoa(parts.join("")), signal: cancellation.signal });
            } finally {
                clearTimeout(timeout);
            }
        }
    } catch {
        // Network Lab may be closed. Browsing history is never queued for delivery later.
    } finally {
        pending.length = 0;
        sending = false;
    }
}

extension.webRequest.onCompleted.addListener(details => capture(details, false), filter);
extension.webRequest.onBeforeRedirect.addListener(details => capture(details, false), filter);
extension.webRequest.onErrorOccurred.addListener(details => capture(details, true), filter);
