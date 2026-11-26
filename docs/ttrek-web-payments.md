# payments

Mount `ttrek-web-user` and `ttrek-web-payments`. To create a checkout or reconcile a payment, use a signed-in buyer’s same-origin POST on the current live preview. The host supplies the buyer and project. The prefix in the returned URL follows the manifest.

## payments availability

Returns a boolean indicating whether Stripe test billing is connected for this mounted preview. A signed-out GET can call it. Use it when rendering the Buy action so the page reflects changes the owner makes in App settings.

```tcl
render product.jinja [dict create checkout_enabled [list BOOL [payments availability]]]
```

When disabled, show visitors “Checkout is temporarily unavailable.” Call `payments order_checkout` or `payments payment_status` directly in the POST. If billing disconnects after the page was shown, the host returns HTTP 503 and rolls back the request transaction. The same visitor message appears on direct billing links. The owner can connect Stripe in the editor’s **App settings**.

## payments order_checkout amount currency

Creates a local checkout quote. Supply a positive integer of at most eight digits in the smallest currency unit and a three-letter lowercase currency code. The result is a Tcl dictionary with `id` and `checkout_url`.

For example, a booking for three nights at 14000 cents per night costs 42000 cents. Calculate nights and rate on the server. In the booking POST, create the checkout and save its ID with the booking in the same handler transaction. For a retry of an existing booking, reuse its saved checkout. Each call creates a new quote.

```tcl
set total [expr {$nights * $nightly_rate}]
set checkout [payments order_checkout $total usd]
set row [dict create buyer_id [dict get $user id] nights $nights total $total checkout_id [dict get $checkout id]]
persist db_execute [persist db_values [persist db_insert bookings] $row]
render booking.jinja [dict create pay_url [list S [dict get $checkout checkout_url]]]
```

Declare the corresponding fields in the bookings schema, including a non-null text `buyer_id`. For retries, status checks, and cancellations, look up the booking by its ID and the signed-in buyer before calling the payment adapter. Scope booking updates and deletes by the same two fields. Also include `bookings` in `memberWriteProtectedTables` for this buyer-owned example. In the template, use `<a href="{{ pay_url }}">Pay for this booking</a>`. The billing page displays the frozen quote and handles card collection and submission. Fixed catalog offers still use the mount’s `/checkout/:offer` route.

## payments payment_status checkout_id

Read the checkout ID from the buyer’s stored booking and call this command in a signed-in POST. It can reconcile a successful provider payment into local billing records. It returns a string. Only `succeeded` authorizes fulfillment. Treat `unbound`, `processing`, `requires_action` and other statuses as unpaid. Record fulfillment once, even when the visitor submits the form twice.

```tcl
set status [payments payment_status [dict get $booking checkout_id]]
if {$status ne "succeeded"} {return [respond 409 "Payment has not completed."]}
```

The browser returns to billing after payment. Provide a way to revisit the booking and check its status. The host rejects disallowed requests (403), malformed amounts or IDs (422), unknown or foreign orders (404) and disconnected billing (503). Smoke validation reports billing available, supplies a sample checkout, and returns `unbound` without contacting Stripe.

## payments close_checkout checkout_id

Use a signed-in buyer's POST and the checkout ID stored on that buyer's order. This operation closes an unused quote or attempts to cancel its existing payment. On `succeeded`, record the sale. On `canceled`, release the hold. On `processing`, an error, or any other nonterminal outcome, keep the hold and reconcile again. The same rules apply after the local hold deadline. A pending submission can reach the provider before its ID is saved. Retrying the original billing submission uses its original idempotency key.
