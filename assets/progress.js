// Stripe may append authorization parameters on a bank redirect. Poll only the local checkout path.
(() => {
    const panel = document.querySelector("#payment-progress");
    const path = location.pathname;
    if (location.search || location.hash) history.replaceState(null, "", path);
    let delay = 2000;
    function display(status) {
        const success = status === "succeeded";
        const failed = status === "failed" || status === "canceled";
        panel.querySelector("[data-waiting]").hidden = success || failed;
        panel.querySelector("[data-success]").hidden = !success;
        panel.querySelector("[data-failure]").hidden = !failed;
        if (success) {
            let destination = panel.dataset.billing;
            try {
                const saved = sessionStorage.getItem(path);
                if (saved && /^\/(?!\/)/.test(saved) && new URL(saved, location.origin).origin === location.origin) destination = saved;
                sessionStorage.removeItem(path);
            } catch {}
            location.replace(destination);
        }
        return success || failed;
    }
    async function poll() {
        try {
            const response = await fetch(path, {headers: {Accept: "application/json"}, cache: "no-store", redirect: "error"});
            if (response.status === 401 || response.status === 403 || response.status === 404) {
                location.replace(panel.dataset.billing);
                return;
            }
            if (!response.ok) throw new Error();
            if (display((await response.json()).status)) return;
            delay = 2000;
        } catch {
            delay = Math.min(delay * 2, 15000);
        }
        setTimeout(poll, delay);
    }
    if (!display(panel.dataset.status)) setTimeout(poll, delay);
})();
