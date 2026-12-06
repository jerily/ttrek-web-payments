"use strict";

// Keep card data inside Stripe's iframe; submit billing fields directly to Stripe.
function cardEntry(form, stripe, onReady) {
    const mode = form.dataset.mode;
    const options = {mode, currency: form.dataset.currency, allowedPaymentMethodTypes: ["card"]};
    if (form.dataset.setupFutureUsage) options.setupFutureUsage = form.dataset.setupFutureUsage;
    if (mode !== "setup") options.amount = Number(form.dataset.amount);
    const elements = stripe.elements(options);
    const inputs = Array.from(form.querySelectorAll("[data-billing]"));
    const addressKeys = new Set(["line1", "line2", "city", "state", "country", "postal_code"]);
    const fieldOptions = {};
    for (const input of inputs) {
        const key = input.dataset.billing;
        if (addressKeys.has(key)) {
            fieldOptions.address ??= {};
            fieldOptions.address[key === "postal_code" ? "postalCode" : key] = "never";
        } else {
            fieldOptions[key] = "never";
        }
    }
    const methods = (form.dataset.allowedPaymentMethods || "card google_pay apple_pay").split(/\s+/);
    const payment = elements.create("payment", {
        fields: {billingDetails: fieldOptions},
        wallets: {
            googlePay: methods.includes("google_pay") ? "auto" : "never",
            applePay: methods.includes("apple_pay") ? "auto" : "never",
            link: form.dataset.linkWallet === "auto" ? "auto" : "never"
        }
    });
    payment.on("ready", onReady);
    payment.on("loaderror", () => {document.querySelector("#error").textContent = form.dataset.paymentFieldsCouldNotLoad;});
    payment.mount("#payment-element");
    return async function submit(body) {
        const {error} = await elements.submit();
        if (error) throw error;
        const step = await requestStep(form, body);
        if (step.mode === "complete") return;
        const details = {};
        for (const input of inputs) {
            const key = input.dataset.billing;
            let value = input.value.trim();
            if (key === "country") value = value.toUpperCase();
            if (!value) continue;
            if (addressKeys.has(key)) {
                details.address ??= {};
                details.address[key] = value;
            } else {
                details[key] = value;
            }
        }
        const confirmation = {
            elements, clientSecret: step.client_secret, redirect: "if_required",
            confirmParams: {return_url: new URL(form.dataset.processing || form.dataset.return, location.origin).href}
        };
        const data = {billing_details: details};
        if (mode === "setup" || options.setupFutureUsage === "off_session") data.allow_redisplay = "always";
        confirmation.confirmParams.payment_method_data = data;
        const result = step.mode === "setup"
            ? await stripe.confirmSetup(confirmation)
            : await stripe.confirmPayment(confirmation);
        if (result.error) throw result.error;
    };
}

// Mount Elements on first use of card entry. Stored cards confirm on-session
// with the method verified by the server and need no card-entry fields.
function checkout(form, stripe) {
    const picker = form.elements.namedItem("saved_card");
    const button = form.querySelector("button");
    const element = form.querySelector("#payment-element");
    const inputs = form.querySelectorAll("[data-billing]");
    const address = form.querySelector("#billing-address");
    if (address) {
        const originals = new Map();
        function fillAddress() {
            const values = address.value ? JSON.parse(address.value) : {};
            for (const input of inputs) {
                if (Object.hasOwn(values, input.dataset.billing)) {
                    if (!originals.has(input)) originals.set(input, input.value);
                    input.value = values[input.dataset.billing];
                } else if (originals.has(input)) {
                    input.value = originals.get(input);
                    originals.delete(input);
                }
            }
        }
        address.addEventListener("change", fillAddress);
        if (address.value) fillAddress();
    }
    let enterCard;
    let ready = false;
    function selectMethod() {
        const saved = Boolean(picker?.value);
        element.hidden = saved;
        if (address) address.closest("label").hidden = saved;
        for (const input of inputs) {
            input.disabled = saved;
            input.closest("label").hidden = saved;
        }
        button.disabled = !saved && !ready;
        if (!saved && !enterCard) {
            enterCard = cardEntry(form, stripe, () => {
                ready = true;
                if (!picker?.disabled) button.disabled = false;
            });
        }
    }
    picker?.addEventListener("change", selectMethod);
    selectMethod();
    return async function submit() {
        const body = new URLSearchParams(new FormData(form));
        const saved = Boolean(picker?.value);
        if (picker) picker.disabled = true;
        try {
            if (!saved) return await enterCard(body);
            const step = await requestStep(form, body);
            if (step.mode === "complete") return;
            const data = {payment_method: step.payment_method,
                return_url: new URL(form.dataset.processing || form.dataset.return, location.origin).href};
            const result = step.mode === "setup"
                ? await stripe.confirmCardSetup(step.client_secret, data)
                : await stripe.confirmCardPayment(step.client_secret, data);
            if (result.error) throw result.error;
        } finally {
            if (picker) picker.disabled = false;
        }
    };
}

// Request only the signed-in buyer's existing checkout or pending reload.
async function requestStep(form, body = new URLSearchParams(new FormData(form))) {
    const response = await fetch(form.action, {
        method: "POST", credentials: "same-origin", body
    });
    if (!response.ok) throw new Error(await response.text());
    return response.json();
}

async function loadBillingStripe(moduleUrl, key) {
    try {
        // Older custom templates supply Stripe.js directly.
        const loadStripe = moduleUrl ? (await import(moduleUrl)).loadStripe : globalThis.Stripe;
        return await loadStripe(key);
    } catch {
        return null;
    }
}

async function startBilling(moduleUrl) {
    const form = document.querySelector("#checkout, #recover");
    if (!form) return;
    const message = document.querySelector("#error");
    const button = form.querySelector("button");
    button.disabled = true;
    let submit;
    if (form.id === "recover") {
        button.disabled = false;
        submit = async () => {
            const step = await requestStep(form);
            if (step.mode !== "action") return;
            const stripe = await loadBillingStripe(moduleUrl, form.dataset.key);
            if (!stripe) throw new Error(form.dataset.stripeCouldNotLoadRefreshToTryAgain);
            const result = await stripe.handleNextAction({clientSecret: step.client_secret});
            if (result.error) throw result.error;
        };
    } else {
        const stripe = await loadBillingStripe(moduleUrl, form.dataset.key);
        if (!stripe) {
            message.textContent = form.dataset.stripeCouldNotLoadRefreshToTryAgain;
            return;
        }
        submit = checkout(form, stripe);
    }
    form.addEventListener("submit", async (event) => {
        event.preventDefault();
        if (button.disabled) return;
        button.disabled = true;
        message.textContent = "";
        try {
            if (form.dataset.processing) {
                try { sessionStorage.setItem(form.dataset.processing, form.dataset.return); } catch {}
            }
            await submit();
            location.assign(form.dataset.processing || form.dataset.return);
        } catch (error) {
            message.textContent = error.message || form.dataset.paymentCouldNotBeConfirmedTryAgain;
            button.disabled = false;
        }
    });
}

startBilling(document.currentScript?.dataset.stripeModule);
