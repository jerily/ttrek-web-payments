// The order page is private to the buyer. Fulfillment can finish while this tab is closed.
(() => {
    const billing = document.querySelector(".web-payments-billing");
    const pending = document.querySelector("[data-payment-pending]");

    function snapshot(element) {
        const copy = element.cloneNode(true);
        for (const token of copy.querySelectorAll('input[name="csrf"]')) token.remove();
        return copy.innerHTML;
    }
    const original = billing && snapshot(billing);
    function idle() {
        return !document.hidden && !billing?.contains(document.activeElement) && !billing?.querySelector("details[open]");
    }
    async function watch() {
        try {
            if (idle()) {
                const response = await fetch(location.pathname + location.search, {cache: "no-store", redirect: "error"});
                if ([401, 403, 404].includes(response.status)) return;
                if (response.ok) {
                    const page = new DOMParser().parseFromString(await response.text(), "text/html");
                    const next = page.querySelector(".web-payments-billing");
                    const changed = pending ? !page.querySelector("[data-payment-pending]") : next && snapshot(next) !== original;
                    if (changed && idle()) {
                        location.reload();
                        return;
                    }
                }
            }
        } catch {}
        setTimeout(watch, 5000);
    }
    setTimeout(watch, 5000);
})();
