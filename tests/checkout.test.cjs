const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const vm = require("node:vm");

const source = fs.readFileSync(path.join(__dirname, "../assets/checkout.js"), "utf8");

// Execute the shipped browser script with the DOM and the Stripe.js boundary supplied by the test.
async function browser(mode, profile, options = {}) {
    const {step = mode, linkWallet, allowedPaymentMethods, customerSessionUrl, picker, setupFutureUsage, loaderSource, loadFailure} = options;
    const calls = [];
    const button = {disabled: true};
    const message = {};
    const location = {origin: "https://billing.example", assign(value) {calls.push(["return", value]);}};
    let submit;
    let ready;
    let change;
    const inputs = Object.entries(profile).map(([key, value]) => {
        const label = {};
        return {dataset: {billing: key}, value, closest: () => label};
    });
    const form = {
        id: mode === "recover" ? "recover" : "checkout",
        elements: {namedItem: () => picker},
        action: "https://billing.example/billing/submit",
        dataset: {stripeCouldNotLoadRefreshToTryAgain: "Stripe could not load", setupFutureUsage, key: "pk_test_fixture", customerSessionUrl, mode, linkWallet, allowedPaymentMethods, amount: "1000", currency: "usd", return: "/billing/return"},
        querySelector: selector => selector === "button" ? button : {},
        querySelectorAll: () => inputs,
        addEventListener(event, fn) {if (event === "submit") submit = fn;}
    };
    const fake = {
        elements(options) {
            calls.push(["elements", options]);
            return {
                create(type, config) {
                    calls.push(["createElement", type, config]);
                    return {mount() {ready();}, on(event, fn) {if (event === "ready") ready = fn; if (event === "change") change = fn;}};
                },
                async submit() {calls.push(["validate"]); return state.validation || {};}
            };
        },
        async handleNextAction(options) {calls.push(["handleNextAction", options]); return {};},
        async confirmCardPayment(secret, data) {calls.push(["confirmCardPayment", secret, data]); return state.confirmation || {};},
        async confirmCardSetup(secret, data) {calls.push(["confirmCardSetup", secret, data]); return state.confirmation || {};},
        async confirmSetup(options) {calls.push(["confirmSetup", options]); return {};},
        async confirmPayment(options) {calls.push(["confirmPayment", options]); return state.confirmation || {};}
    };
    const state = {
        async fetch(url, opts) {
            calls.push(["fetch", url, opts.body.toString()]);
            return {ok: true, json: async () => ({mode: step, client_secret: "secret_fixture", payment_method: "pm_verified"})};
        }
    };
    const moduleUrl = "/_ttrek/components/stripe-js.fixture.js";
    const context = vm.createContext({
        document: {currentScript: {dataset: {stripeModule: moduleUrl}}, querySelector(selector) {return selector === "#error" ? message : form;}},
        location, URL, URLSearchParams,
        FormData: class extends URLSearchParams {constructor() {super({csrf: "proof", order: "checkout_fixture"}); if (picker && !picker.disabled) this.set("saved_card", picker.value);}},
        fetch: (...args) => state.fetch(...args)
    });
    const requests = [];
    function stripeFactory(key) {
        assert.equal(key, form.dataset.key);
        if (loadFailure === "remote") throw new Error("offline");
        return loadFailure === "null" ? null : fake;
    }
    let loader;
    if (loaderSource) {
        // Simulate js.stripe.com's response. Run the installed npm loader and
        // checkout controller unchanged, including the dynamically inserted script.
        context.window = context;
        context.document.querySelectorAll = () => [];
        context.document.createElement = () => new EventTarget();
        context.document.head = {appendChild(script) {
            requests.push(script.src);
            queueMicrotask(() => {
                context.Stripe = Object.assign(stripeFactory, {version: "endive"});
                script.dispatchEvent(new Event("load"));
            });
        }};
        loader = new vm.SourceTextModule(loaderSource, {context});
    } else {
        loader = new vm.SyntheticModule(["loadStripe"], function () {
            this.setExport("loadStripe", stripeFactory);
        }, {context});
    }
    await loader.link(() => {});
    await loader.evaluate();
    await vm.runInContext(source, context, {importModuleDynamically: async specifier => {
        assert.equal(specifier, moduleUrl);
        if (loadFailure === "module") throw new Error("missing module");
        return loader;
    }});
    return {calls, requests, state, message, form, button, inputs, select: value => change({value}), submit: () => submit({preventDefault() {}})};
}

for (const [mode, step, method] of [["setup", "setup", "confirmSetup"], ["payment", "payment", "confirmPayment"],
                                    ["subscription", "payment", "confirmPayment"], ["subscription", "setup", "confirmSetup"]]) {
    test(mode + " confirms the " + step + " returned after Submit", async () => {
        const ctx = await browser(mode, {postal_code: "90210", country: "us", email: "buyer@example.com"}, {step});
        assert.deepEqual(ctx.calls.map(call => call[0]), ["elements", "createElement"]);
        assert.deepEqual(Array.from(ctx.calls[0][1].allowedPaymentMethodTypes), ["card"]);
        assert.equal(ctx.calls[1][2].wallets.link, "never");
        const fields = ctx.calls[1][2].fields.billingDetails;
        assert.equal(fields.address.postalCode, "never");
        assert.equal(fields.email, "never");
        await ctx.submit();
        assert.deepEqual(ctx.calls.slice(2).map(call => call[0]), ["validate", "fetch", method, "return"]);
        assert.equal(ctx.calls[3][2], "csrf=proof&order=checkout_fixture");
        const params = ctx.calls[4][1].confirmParams;
        assert.equal(params.payment_method_data.billing_details.address.country, "US");
        assert.equal(params.payment_method_data.billing_details.address.postal_code, "90210");
        assert.equal(params.return_url, "https://billing.example/billing/return");
    });
}

for (const [methods, google, apple] of [
    [undefined, "auto", "auto"], ["card", "never", "never"],
    ["card google_pay", "auto", "never"], ["card apple_pay", "never", "auto"]
]) {
    test("checkout wallet visibility for " + (methods || "default methods"), async () => {
        const ctx = await browser("payment", {}, {allowedPaymentMethods: methods});
        const wallets = ctx.calls[1][2].wallets;
        assert.equal(wallets.googlePay, google);
        assert.equal(wallets.applePay, apple);
    });
}

test("one-time card reuse matches the frozen checkout terms", async () => {
    for (const usage of [undefined, "off_session"]) {
        const ctx = await browser("payment", {}, {setupFutureUsage: usage});
        await ctx.submit();
        assert.equal(ctx.calls[0][1].setupFutureUsage, usage);
        const data = ctx.calls.find(call => call[0] === "confirmPayment")[1].confirmParams.payment_method_data;
        assert.equal(data.allow_redisplay, usage ? "always" : undefined);
    }
});

test("checkout allows Stripe to offer Link when configured", async () => {
    const ctx = await browser("payment", {}, {linkWallet: "auto"});
    assert.equal(ctx.calls[1][2].wallets.link, "auto");
});

test("two clicks while checkout is pending send one POST", async () => {
    const ctx = await browser("payment", {});
    await Promise.all([ctx.submit(), ctx.submit()]);
    assert.equal(ctx.calls.filter(call => call[0] === "fetch").length, 1);
});

test("a server rejection keeps the form usable without confirming a payment", async () => {
    const ctx = await browser("setup", {});
    ctx.state.fetch = async () => ({ok: false, text: async () => "Review your price."});
    await ctx.submit();
    assert.equal(ctx.message.textContent, "Review your price.");
    assert.equal(ctx.button.disabled, false);
    assert.equal(ctx.calls.some(call => call[0] === "confirmSetup"), false);
});

test("invalid Elements input leaves the checkout local", async () => {
    const ctx = await browser("payment", {postal_code: ""});
    ctx.state.validation = {error: {message: "Check your card details."}};
    await ctx.submit();
    assert.deepEqual(ctx.calls.map(call => call[0]), ["elements", "createElement", "validate"]);
    assert.equal(ctx.message.textContent, "Check your card details.");
    assert.equal(ctx.button.disabled, false);
});

test("saved card skips external billing fields and a new card restores them", async () => {
    const ctx = await browser("payment", {postal_code: ""}, {allowedPaymentMethods: "card", customerSessionUrl: "/billing/customer-session"});
    assert.deepEqual(ctx.calls[0], ["fetch", "/billing/customer-session", "csrf=proof"]);
    assert.equal(ctx.calls[1][1].customerSessionClientSecret, "secret_fixture");
    ctx.select({type: "card", payment_method: {id: "pm_saved"}});
    assert.equal(ctx.inputs[0].disabled, true);
    assert.equal(ctx.inputs[0].closest("label").hidden, true);
    await ctx.submit();
    const params = ctx.calls.find(call => call[0] === "confirmPayment")[1].confirmParams;
    assert.equal(params.payment_method_data, undefined);
    ctx.select({type: "card"});
    assert.equal(ctx.inputs[0].disabled, false);
    assert.equal(ctx.inputs[0].closest("label").hidden, false);
});

test("a declined saved card can be replaced on the same checkout", async () => {
    const ctx = await browser("payment", {postal_code: "90210"}, {allowedPaymentMethods: "card", customerSessionUrl: "/billing/customer-session"});
    ctx.select({type: "card", payment_method: {id: "pm_saved"}});
    ctx.state.confirmation = {error: {message: "Choose another card."}};
    await ctx.submit();
    assert.equal(ctx.message.textContent, "Choose another card.");
    assert.equal(ctx.button.disabled, false);
    ctx.select({type: "card"});
    ctx.state.confirmation = {};
    await ctx.submit();
    assert.equal(ctx.calls.filter(call => call[0] === "return").length, 1);
    assert.deepEqual(ctx.calls.filter(call => call[0] === "fetch").map(call => call[2]),
        ["csrf=proof", "csrf=proof&order=checkout_fixture", "csrf=proof&order=checkout_fixture"]);
});

for (const [mode, step, confirm] of [["payment", "payment", "confirmCardPayment"],
                                     ["subscription", "setup", "confirmCardSetup"]]) {
    test(mode + " uses the stored card without mounting Elements and allows a new card after decline", async () => {
        const picker = {value: "bill_fixture", addEventListener(event, fn) {this.change = fn;}};
        const ctx = await browser(mode, {postal_code: ""}, {step, picker});
        assert.equal(ctx.inputs[0].disabled, true);
        assert.equal(ctx.button.disabled, false);
        ctx.state.confirmation = {error: {message: "Choose another card."}};
        await ctx.submit();
        assert.deepEqual(ctx.calls.map(call => call[0]), ["fetch", confirm]);
        assert.match(ctx.calls[0][2], /saved_card=bill_fixture/);
        assert.equal(ctx.calls[1][2].payment_method, "pm_verified");
        assert.equal(ctx.message.textContent, "Choose another card.");
        picker.value = "";
        picker.change();
        assert.equal(ctx.inputs[0].disabled, false);
        ctx.state.confirmation = {};
        await ctx.submit();
        assert.equal(ctx.calls.at(-1)[0], "return");
    });
}

test("pending reload asks Stripe to handle required action before returning", async () => {
    const ctx = await browser("recover", {}, {step: "action"});
    assert.equal(ctx.button.disabled, false);
    await ctx.submit();
    assert.deepEqual(ctx.calls.map(call => call[0]), ["fetch", "handleNextAction", "return"]);
    assert.equal(ctx.calls[1][1].clientSecret, "secret_fixture");
});

for (const failure of ["module", "remote", "null"]) {
    test("checkout stays disabled when Stripe fails to load: " + failure, async () => {
        const ctx = await browser("payment", {}, {loadFailure: failure});
        assert.equal(ctx.button.disabled, true);
        assert.equal(ctx.message.textContent, "Stripe could not load");
        assert.deepEqual(ctx.calls, []);
    });
}

// make test supplies the installed module returned by the Tcl asset handler.
const hasStripeModule = process.argv.includes("--stripe-module-stdin");
test("installed stripe-js module loads Endive and completes reload recovery", {skip: !hasStripeModule}, async () => {
    const source = fs.readFileSync(0, "utf8");
    assert.ok(source.length > 0);
    const ctx = await browser("recover", {}, {step: "action", loaderSource: source});
    assert.deepEqual(ctx.requests, []);
    await ctx.submit();
    assert.deepEqual(ctx.requests, ["https://js.stripe.com/endive/stripe.js"]);
    assert.deepEqual(ctx.calls.map(call => call[0]), ["fetch", "handleNextAction", "return"]);
});
