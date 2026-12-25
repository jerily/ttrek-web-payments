# ttrek-web-payments

A mountable Tcl billing page with deferred Stripe checkout, saved cards, subscriptions and automatic credit reloads. It uses the private core and subscriptions SDKs. All application records live in the host’s `tpersist` database. Billing storage supports SQLite, PostgreSQL and MySQL 8. The signed-in HTTP mount also needs a session backend for the selected database.

## Mount

```tcl
package require ttrek-web-payments
::ttrek::web::payments::initdb $connection
set config [dict create stripe_publishable_key $publishableKey \
    catalog_file /etc/myapp/billing-catalog.json \
    cancellation_modes {period_end immediate} auto_reload_enabled true]
set secrets [dict create stripe_secret_key $secretKey stripe_webhook_secret $endpointSecret]
set options [dict create -config $config -secret_config $secrets]
set context [dict create dependencies [dict create ttrek-web-user $users] options $options]
set mounted [::ttrek::web::payments::mount $router $context]
set billing [dict get $mounted service]
```

Run `initdb` during deployment before starting workers. On an existing database it adds revision counters to accounts and orders and preserves existing text columns and their values. On MySQL 8, provision the billing database with the `utf8mb4_0900_bin` collation so identifiers compare exactly. Mount before a catch-all route. Each worker owns its service and borrows its database connection. Destroy the service before releasing the account store. Set `prefix` on the context to change the default `/billing`. Pass an empty router to prepare a service without installing its routes.

| Configuration | Behavior |
| --- | --- |
| `checkout_fields minimal` | Default. Collects postal code alongside the Stripe-hosted card fields. Stripe can request a country or other details it requires. |
| `checkout_fields full` | Adds name, street, apartment, city, state or region, postal code, and country. |
| `custom_fields {name email postal_code}` | Collects the listed fields in order. Also accepts phone, line1, line2, city, state, and country. Can be paired with `checkout_fields custom`. |
| `allowed_payment_methods` | Defaults to `{card google_pay apple_pay}`. Include `card` and either or both wallets. Use `{card}` for card entry alone with the default Link setting. Stripe displays enabled wallets when eligible. |
| `disable_stripe_link` | Defaults to true. Set to false to let Stripe offer Link to eligible customers in the Payment Element. |
| `catalog_file` | Reads the JSON catalog at mount time. Without a file, offers come from active Stripe prices and their products. |
| `subscription_switch_mode` | `immediate` (default), `next_renewal`, or `disabled` for customer changes within a subscription group. |
| `cancellation_modes` | `{period_end}` by default. Allow `immediate`, both modes, or `{}` to disable cancellation. |
| `auto_reload_enabled` | Defaults to false. Enables customer enrollment and off-session charging. |
| `request_three_d_secure` | Defaults to false. Set to true to request a [3D Secure challenge](https://docs.stripe.com/payments/3d-secure/authentication-flow#manual-three-ds) when buyers pay with a new or saved card, save a card or start a subscription. The issuer decides whether to show a prompt. |
| `stripe_usage` | With the default `off_session`, new one-time checkouts save the card for future use. With `on_session`, one-time checkout does not request saving. Explicit save-card checkouts use the configured value as their SetupIntent usage. |
| `stripe_document_link_mode` | `hosted_invoice` (default) links to the Stripe invoice page and issues invoices for new one-time purchases and reloads. `receipt` links payments and charges to their Stripe receipts and invoices to their hosted pages. `off` hides the links. |
| `billing_show_plans` | Defaults to true. Set to false to hide recurring offers on Billing. One-time offers and existing subscription controls remain available. |
| `billing_history_layout` | `separate` shows Payments, Charges, and Refunds when they have records. `invoices_only` displays invoices and failed automatic payments on Billing. `hidden` skips all three sections and their history requests. Defaults to `hidden` with `hosted_invoice` and `separate` with `receipt` or `off`. |
| `setup_currency` | Currency for the deferred save-card form. Defaults to `usd`. |

### Page templates

In `app.json`, set `master_template` to a filename under `templates/` to select a project layout. Omitting it inherits the application layout when available. Set it to `""` to use the package layout. The selected filename also determines the `layoutContexts` provider.

Use the same trusted Jinja layout source for account and billing mounts. The master supplies a `body` block. The packaged billing and checkout children include their stylesheet and load the local checkout controller on checkout or reload recovery. The controller imports the named `stripe-js` component and uses the publishable key to load Stripe.js directly from Stripe. A native mount installs the shared component route on its router.

```tcl
set siteMaster [::ttrek::web::core::read_text /etc/myapp/templates/layout-page.html.jinja]
dict set config master_template $siteMaster
dict set config title {Example Shop}
dict set config properties [dict create account_url [list S /members]]
set options [dict create -config $config -secret_config $secrets]
set context [dict create prefix /pay dependencies [dict create ttrek-web-user $users] options $options]
set billing [dict get [::ttrek::web::payments::mount $router $context] service]
```

Full pages use `layout-base.jinja` and fill its `content` block. Supply this name in the mount’s `templates` dictionary to share the application layout.

| Mount config option | Behavior |
| --- | --- |
| `master_template` | Trusted template source replacing `layout-page.html.jinja` on this mount. |
| `templates` | Dictionary of template names and sources. Entries override the packaged templates. A nonempty `master_template` takes precedence over the dictionary’s `layout-page.html.jinja`. |
| `template_renderer` | Trusted Tcl command prefix called with a template filename and JSON context. The host owns template loading, validation, and rendering when it supplies this option. |
| `validate_templates` | Defaults to true. Validates the composed templates at mount time with the built-in renderer. Call `::ttrek::web::payments::prepare_templates $config` to prepare the same dictionary during packaging. |
| `properties` | Extra typed template fields, e.g. `[dict create account_url [list S /members]]`. Package fields take precedence. |
| `title` | Site name supplied to the master as `brand`. Defaults to `Billing`. The page supplies its own `title`. |
| `assets_url` | Base URL for billing.css and checkout.js. Defaults to the page prefix plus `/assets`. Use a same-origin location permitted by the payment CSP. The shared Stripe loader uses its own versioned URL under `/_ttrek/components/`. |

Payment pages supply `view`, `prefix`, `signed_in`, and `permissions` to the layout. Use the billing `prefix` for payment actions and the account mount URL for account navigation. The same options apply to `prepare_mount`. A storefront rendering its own authenticated checkout can call `$service page checkout $typedFields $uid` on a service prepared with `-user`.

The [example catalog](examples/catalog.json) uses Stripe product, price, and legacy plan IDs. Replace them with IDs from the configured Stripe account and mode. Give each offer a unique `lookup_key` or use its provider ID. Prices use integer minor units. One-time credit packs specify `metadata.credits`. Legacy entries in `plans` use `amount` and `interval`. Checkout supports fixed per-unit offers.

## Exclusive subscription groups

Assign the same `metadata.subscription_group` to recurring offers that share a limit of one subscription per billing account. For example, publish two cadences from a catalog administrator POST:

```tcl
payments create_offer desk_monthly Monthly 2900 usd month relay_desk
payments create_offer desk_annual Annual 29000 usd year relay_desk
```

File catalogs put `subscription_group` in each recurring price’s `metadata` object. Opening a checkout reserves nothing. Submission claims the group in the database before sending the idempotent Stripe request. A pending checkout can be continued through Billing. Active, trialing, paused, past-due and unpaid subscriptions hold the group. A cancellation scheduled for period end holds it until Stripe reports cancellation. **Keep subscription** turns renewal back on during that period. Once a subscription ends or its initial payment expires, either cadence is available again.

The mount setting `subscription_switch_mode` controls price changes on active, single-item subscriptions within a group. Its default, `immediate`, replaces the existing item and invoices the prorated change. If payment cannot complete, the subscription keeps its current price. Set `next_renewal` to schedule a change at the end of the paid period, or `disabled` to turn switching off. Billing shows the scheduled plan and effective date. Canceling the subscription also removes its scheduled plan change. A subscription marked to end must be kept before its plan can be changed.

A native service subclass that renders its own plan choices can override `SwitchTerms {account sub item offer quote}`. Return the expected `quote`, the `mode` and the Stripe update `fields` for immediate changes. Bind any change in timing or price treatment to a distinct quote shown to the buyer. The service rechecks the quote against the current subscription and offer before writing to Stripe.

A signed-in application can call `payments group_status relay_desk`. It reads the stored subscription state. Its `state` is `available`, `pending` (with an owned `checkout_url`), `occupied`, `conflict` or `unavailable`. Checkout verifies Stripe across all customer subscription pages, including subscriptions created outside the application. If multiple subscriptions already occupy the group, Billing shows a conflict for support to resolve.

## Styling Billing

Both billing views use the same `.web-payments-billing` wrapper. Load your app stylesheet in the master template. For a generated app, put the overrides in `public/style.css`. The package defines its custom properties at zero specificity so these values also work when the app stylesheet loads first.

```css
.web-payments-billing {
  --billing-accent: var(--brand-color, #2457a7);
  --billing-surface: var(--panel-color, #fff);
  --billing-text: var(--text-color, #192735);
  --billing-border: var(--line-color, #cbd5df);
  --billing-radius: .5rem;
  --billing-row-padding: .7rem;
}
```

Set `--billing-muted` for secondary text or let it follow the surface and text colors. Use the app's foreground and surface colors as a pair when it supports dark mode.

| To change | Selector inside `.web-payments-billing` |
| --- | --- |
| Balance panel and credit total | `.billing-balance`, `.billing-total` |
| Section panels or just invoices | `.billing-panel`, `.billing-panel[data-resource="invoices"]` |
| History rows, amounts and dates | `.billing-row`, `.billing-detail`, `.billing-date` |
| Status pills, optionally by Stripe status | `.billing-status`, e.g. `.billing-status[data-status="paid"]` |
| Invoice and receipt links | `.billing-document` |

## Billing references

Billing stores the reference issued by the core allocator for `payments_billing_account` in `wp_accounts.support_id`. The billing page displays it as `#ACCT-123-456-789`. Subscription rows show the price nickname or product name and cadence. Payments and charges display the method used, including card brand and last four digits when available. The encrypted history cache retains these details for offline display.

Billing reads the signed-in buyer’s local records and updates automatically. After checkout, an accessible processing indicator follows the local checkout status until a signed event records the outcome. An automatic renewal’s `invoice.payment_failed` or an off-session reload’s `payment_intent.payment_failed` records a failure in Billing. Interactive declines stay in checkout. An open automatic invoice with an outstanding balance can offer **Pay now** through `payments pay_invoice`. A signed `invoice.paid` removes the action and preserves the earlier failure in history.

With `hosted_invoice`, **view** opens Stripe’s hosted page for a paid invoice. Customers can download both PDFs there. The service records whether to issue an invoice when it reserves a checkout or automatic reload. After settlement it creates a one-line invoice for that customer with automatic collection disabled and attaches the original successful PaymentIntent. A retried webhook resumes issuance. If a Stripe customer invoice balance changes the amount due, the service stops issuance for reconciliation and preserves the settled purchase. Stripe Invoicing fees may apply. Existing purchases receive links when Stripe already has an associated invoice. Billing stores the document reference with the encrypted history row. Opening a saved document retrieves its current URL from Stripe for the signed-in customer. [Stripe hosted invoice page](https://docs.stripe.com/invoicing/hosted-invoice-page) · [Invoice payments](https://docs.stripe.com/api/invoices/attach_payment) · [Invoicing pricing](https://stripe.com/invoicing/pricing)

Trusted support tooling can call `$service support_lookup ACCT-123-456-789` to resolve the number in the service’s tenant and Stripe mode. The result identifies the local billing account. An unknown reference returns an empty dictionary.

## Billing in a safe interpreter

A signed-in handler reads the same data as the billing page with `payments billing_summary` and `payments catalog`. Pass `history_only` to `billing_summary` for the support ID and configured history sections alone. Each section contains up to ten local rows. Use `payments saved_cards` for eligible local card IDs and labels and `payments checkout_details $checkoutId` for the buyer’s reserved checkout. These reads use local storage. Document and subscription actions use the signed-in customer’s protected routes.

Use `payments offer_checkout $key` to reserve a one-time or recurring catalog offer and `payments setup_checkout` to reserve a save-card checkout. Both return the local `id` and `checkout_url`. Use `payments reload_form` to render automatic reload consent. It supplies the native POST action, the quoted `reload_pack` values and the card IDs accepted by that form, along with the buyer’s current settings.

## One-time payments for a host order

A storefront can create a service with `prepare_mount -store $store -config $config -secret_config $secrets`. Hosts sharing an application transaction can pass `-table_schema` to qualify billing tables in a PostgreSQL schema or attached SQLite database.

Supply `stripe_publishable_key` in `-config` and the matching `stripe_secret_key` in `-secret_config`. HTTP routes also require `stripe_webhook_secret` in `-secret_config`. The standalone host can resolve missing launcher settings from `STRIPE_PUBLISHABLE_KEY`, `STRIPE_SECRET_KEY` and `STRIPE_WEBHOOK_SECRET` before mounting. Each service uses only the keys supplied to that instance. Only the publishable key goes to the browser.

Use `$service order_checkout $uid $amount $currency` in the transaction that freezes the host order. The amount is a server-calculated integer in minor currency units. Save the returned `id`. Link the buyer to `<billing-prefix>/orders/<id>` to open the package checkout page with the frozen amount.

For a host-rendered Payment Element, call `$service reserved_order $uid $id` to read the existing checkout. Pass its `allowed_payment_methods` and `link_wallet` to the template. Use its `terms` for the amount, currency, and optional `setup_future_usage`. When that field is present, show the card-saving notice and pass the value as `setupFutureUsage` when creating Elements. Otherwise omit the Elements option. On payment submission call `$service submit $uid $id` and use its confirmation step with Stripe Elements. Retries use the same checkout and Stripe idempotency key.

Call `$service payment_status $uid $id` to read the buyer’s recorded state. Polling reads only the local database. Use `close_checkout` for explicit cancellation. The signed success handler verifies the amount and currency before recording payment and issuing any invoice.

## Checkout and events

Signed-in buyers can pay for orders, catalog purchases, and subscriptions with a saved card or enter a new card. The default Billing page shows **Edit expiration** only during the saved card’s expiration month (UTC). It updates the card in place without a SetupIntent. Custom forms can call `payments update_card_expiry $saved_card_id $month $year` on a signed-in, CSRF-verified POST. The save-card page asks permission to show the card at future checkouts. The local picker shows cards stored with `allow_redisplay=always`. Verifying a successful one-time payment also records its attached card when the checkout requested saving, so the next checkout can display it. Subscribe to `payment_method.attached`, `payment_method.updated`, `payment_method.automatically_updated`, and `payment_method.detached` so the database reflects card changes.

A storefront with its own checkout can call `$service install_history $router` on a prepared service with `-user`. This mounts the authenticated billing history and stylesheet at its configured prefix. Its Billing page reads the member's saved history. It also registers the signed webhook, local checkout progress and authenticated document routes.

Opening checkout reserves a local quote. Submit checks the quote and creates the intent. For a locally selected card, the server verifies it with Stripe for the signed-in customer before returning the on-session confirmation step. Card entry uses Stripe Elements. Retrying the same submission reuses the original Stripe object. Subscriptions confirm their own first invoice or pending setup. For existing Stripe customers, the host can call `::ttrek::web::payments::link_customer $billing $userId $customerId` after establishing ownership. Billing shows sections that contain records or an actionable subscription notice.

The native picker and the server's verification step both use `CardEligible {kind card}`. A service subclass can scope its redisplay policy to subscription checkouts. The default still requires a card marked `always`. The buyer's account, customer and payment method IDs are checked separately.

Register the HTTPS endpoint `/billing/webhook` for v1 snapshot events. Subscribe to `payment_intent.succeeded`, `payment_intent.payment_failed`, `payment_intent.requires_action`, `payment_intent.canceled`, and `setup_intent.succeeded`. To update the billing history between visits, also subscribe to charge, invoice, customer.subscription, and payment_method events, plus `refund.created`, `refund.updated`, and `refund.failed` for refund status changes. Supply the original bytes as `request.rawBody`, a base64 body with `isBase64Encoded`, or unchanged UTF-8 text. A verified success credits the purchased pack exactly once.

With `request_three_d_secure true`, subscribe to **`invoice.paid`** for subscriptions and allow the Stripe API key to read and update subscriptions. The first paid invoice restores the subscription's card setting to `automatic` for renewals. If that update fails, Stripe can retry the webhook without repeating settlement. One-time payments and card setup use an intent-specific setting. Automatic reloads always use Stripe's normal checks. Stripe or the issuer can still require authentication on subsequent charges.

Run `::ttrek::web::payments::initdb $db` on an existing billing store to add the detached-card marker and the frozen checkout title.

The mount verifies the signature and Stripe mode and resolves the local account before running its listener in a fresh `webhook`-scoped safe interpreter. The default listener calls `payments record_event`. A host can supply Tcl listener code through the trusted `-webhook_handler` option on `mount` or `prepare_mount`. The interpreter exposes the event’s `id`, `type`, `created` and `livemode` in the `event` dictionary. Call `payments record_event` with no arguments to persist the bound delivery. The host acknowledges a handled event once its receipt and local changes commit. A listener error rolls them back so Stripe can retry.

For an application-created order checkout, a standalone app subscribes by declaring `"paymentSettled": "::app::payment_settled"` in `app.json`. Its handler takes `{request params user}` and receives the local buyer in `user id`, the checkout in `params checkout_id`, and `succeeded` in `params status`. The app can update its order and shipments through `persist` in the settlement transaction. A handler failure rolls back the payment and app writes together. Repeated successful deliveries do not notify the app again.

For hosted apps with a separate application database, the trusted `-webhook_settled` callback receives the buyer ID and checkout ID after a signed success matches a paid local order. Delivery can repeat when Stripe retries. The hosted adapter records a receipt in the same app transaction as fulfillment, including when the buyer reconciled the payment before the webhook arrived.

Only webhook code has this write permission. The command takes its account and event from the verified delivery and uses local storage. The native listener owns the existing Stripe lookups and any invoice issuance.

The four browser POST routes verify the session CSRF token and validate submitted fields with `topenapi` before running a payment action. Their request contracts are in [api/operations.json](api/operations.json).

## Credits and workers

```tcl
# Retain the usage ID with the host operation and reuse it when retrying.
set usageId [::ttrek::web::payments::new_id use]
::ttrek::web::payments::spend_credits $billing $userId 5 $usageId

# Call these from a periodic worker with its own tpersist connection.
::ttrek::web::payments::schedule_reloads $billing 100
::ttrek::web::payments::process_reloads $billing -limit 100

# Both single-account operations accept -user_id or -customer_id.
::ttrek::web::payments::schedule_reload $billing -customer_id $stripeCustomerId
::ttrek::web::payments::process_reloads $billing -customer_id $stripeCustomerId
```

A standalone worker can call `prepare_mount` with the same store, configuration and secrets. The scheduler queues one charge per low-balance episode. The worker rechecks consent, price and balance, leases the job, and uses its prefixed KSUID as the Stripe idempotency key. A decline pauses reloads. Bank authentication appears on the billing page. An unresolved submission approaching Stripe’s idempotency retention window is held for reconciliation with the original intent. Re-deliver its success webhook after verifying it in Stripe.

## Storage and keys

Customer mappings, quotes, billing summaries, consents, jobs, receipts and credit ledger entries are tenant- and mode-scoped. Local IDs use type-prefixed `ksuid-tcl` values. Stripe IDs remain external references. Tink AEAD encrypts customer mappings, saved-card references on reload agreements and billing summaries. Keyed MACs support lookups. Card inputs go directly to Stripe. API keys, client secrets and raw webhook bodies stay out of storage.

By default the service borrows the store’s Tink handles. For separate keys, pass `aead_keyset` and `mac_keyset` in `-secret_config`. Use the same persistent keys across workers. Retain decryption keys during AEAD rotation and keep the lookup MAC primary stable until its indexes are migrated.

## Install and test

```sh
ttrek install -y -registry ../private-ttrek-registry -add-pubreg
make test
```

The Tcl suite exercises real sessions, CSRF, persistence and webhook signatures. To include the concurrent debit test, set `WEB_PAYMENTS_TEST_MYSQL` to the TDBC connection options for a disposable MySQL database. Browser flow tests use Node’s built-in test runner and a Stripe.js fixture.

See the [safe interpreter payments command reference](https://github.com/jerily/ttrek.ai/blob/main/docs/payments.md) for generated app handlers.

### Standalone checkout submission and recovery

On a hosted protected POST with the `checkout_submit` capability, or a standalone route bound to the buyer’s order, `payments checkout_submit $checkoutId ?savedCardId?` returns the confirmation step. Pass the local ID from `payments saved_cards` or an empty string for a new card. Reserve and commit the checkout before sending the hosted submission. During standalone reconciliation, `payments checkout_recover $checkoutId $cancel` reads the provider status and can request cancellation when `$cancel` is true. Each operation requires its own route or worker grant and the checkout bound to that buyer and order.

Use signed-in, CSRF-protected POST routes for buyer billing actions. Read each record, card, quote, and allowed mode from the same buyer’s stored billing summary. The mount prefix in the checkout URL follows the app’s configuration.

| Generated app command | Buyer action |
| --- | --- |
| `payments pay_invoice $payable_record` | Start checkout for a failed automatic invoice. Redirect to `checkout_url`, or use `checkout_details` and the protected `checkout_submit` flow. |
| `payments confirm_reload` | Resume the pending automatic reload. For `mode action`, call Stripe.js `handleNextAction` with `client_secret`, then wait for the local status using the returned checkout `id`. |
| `payments cancel_subscription $subscription $mode` | Apply an enabled cancellation mode (`period_end`, `immediate`, or `keep` to undo a scheduled end). |
| `payments switch_plan $subscription $offer $quote` | Apply an eligible same-group plan change using an option from `billing_summary switches`. The mount controls immediate or next-renewal changes. A declined immediate change leaves the existing plan active. |
| `payments update_card_expiry $saved_card $month $year` | Update the expiration on the buyer’s saved card. |
| `payments reload_preferences 1 $minimum $reload_pack $card yes` | Use values from `payments reload_form` and require explicit consent to the displayed terms. `payments reload_preferences 0` revokes consent. |
| `payments open_document $document_record` | Get the current URL for an available invoice or receipt after the buyer chooses **View**. |

Package routes, workers, and webhook handlers enter the existing `payments` safe-interpreter command for server-side Stripe requests. Native callers bind one operation and its authenticated arguments. The provider client stays in the server callback. The browser confirms through Stripe.js. Billing retains Stripe’s hosted invoice URL in its encrypted record. **Pay now** uses the invoice’s existing PaymentIntent for browser confirmation.

For a stocked order, `payments order_checkout $amount $currency $hold_seconds` limits how long the buyer can start payment. Omit the last argument for the standard checkout lifetime. A previously submitted payment can still be reconciled after its hold expires.

## Browser assets

The `cdn.files` list in [app.json](app.json) registers the browser files under `assets/`. The host supplies the package URLs in `ttrek_cdn`. Standalone templates retain the original local routes. Register new imports and stylesheets with their sibling files and release a new package version when the bytes change.
