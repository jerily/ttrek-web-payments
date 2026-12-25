package require tcltest
namespace import ::tcltest::test
set root [file dirname [file dirname [file normalize [info script]]]]
set auto_path [linsert $auto_path 0 $root]
# Register the checkout explicitly when the same version is also installed.
apply {{dir} {source [file join $dir pkgIndex.tcl]}} $root
::tcltest::testConstraint mysql [info exists ::env(WEB_PAYMENTS_TEST_MYSQL)]
if {[::tcltest::testConstraint mysql]} {package require tpersist-mysql}
package require ttrek-web-payments
source [file join $root tests fixture.tcl]
set keys [dict create stripe_secret_key sk_test_fixture stripe_webhook_secret whsec_fixture \
    aead_keyset [::tink::aead::create_keyset AES256_GCM] mac_keyset [::tink::mac::create_keyset HMAC_SHA256]]

test three-d-secure-upgrade {the new checkout setting leaves existing data, permissions and saved settings intact} -body {
    set fd [open [file join $root sql migrations 0.2.4--0.2.6.json]]
    try {set step [::tjson::json_to_simple [read $fd]]} finally {close $fd}
    list [dict get $step package] [dict get $step from] [dict get $step to] \
        [dict get $step operations] [dict get $step access] [dict exists $step appJson] [dict getdef $step reviewRequired false]
} -result {ttrek-web-payments 0.2.4 0.2.6 {} {} 0 false}

test catalog-1 {file and live catalog normalize to the same offers and legacy plans work} -setup start -body {
    set fromFile [$service catalog]
    set live [::ttrek::web::payments::prepare_mount -store [dict create -tenant shop -connection $db] \
        -config [dict replace $mountConfig catalog_file {}] -secret_config $keys]
    use_fixture $live [TestStripe new]
    try {
        set plan [::ttrek::web::payments::price_offer plans {id plan_old product prod_1 interval year currency eur amount 123} {id prod_1 name Annual}]
        list [expr {$fromFile eq [$live catalog]}] [dict get $plan amount] [dict get $plan interval]
    } finally {$live destroy}
} -cleanup stop -result {1 123 year}

test handler-version {a co-installed legacy handler cannot shadow catalog support} -setup {
    set child [interp create]
    $child eval [list set dir $root]
    $child eval [list source [file join $root pkgIndex.tcl]]
    $child eval {package ifneeded ttrek-web-payments::handler 1.0 {package provide ttrek-web-payments::handler 1.0}}
} -body {
    $child eval {
        package require ttrek-web-payments::handler 1.0
        info commands ::ttrek::web::payments::validate_offer
    }
} -cleanup {interp delete $child} -result ::ttrek::web::payments::validate_offer

test standalone-checkout-actions {each checkout operation requires its own route grant} -body {
    package require ttrek-web-payments::handler 1.3
    set checkout checkout_000000000000000000000000001
    set target ::ttrek::web::payments::safe_interp_payments
    set policy {access true checkout_actions checkout_submit}
    set flow [$target /billing {expr true} $policy list checkout_submit $checkout]
    catch {$target /billing {expr true} $policy list checkout_recover $checkout true} msg denied
    catch {$target /billing {expr true} true list checkout_submit $checkout} msg hosted
    dict set policy checkout_actions checkout_recover
    catch {$target /billing {expr true} $policy list checkout_recover $checkout maybe} msg invalid
    list $flow [$target /billing {expr true} $policy list checkout_recover $checkout false] \
        [dict get $denied -errorcode] [dict get $hosted -errorcode] [dict get $invalid -errorcode]
} -result {{checkout_submit checkout_000000000000000000000000001} {checkout_recover checkout_000000000000000000000000001 false} {TTREK DATA 403} {TTREK DATA 403} {TTREK DATA 422}}

test create-offer {sandbox creates and reuses a checkout-ready price and rejects mismatched terms} -setup {
    start {catalog_file {}}
    set child [interp create -safe]
    set backend [list apply {{service uid op args} {$service $op $uid {*}$args}} $service $uid]
    interp alias $child payments {} ::ttrek::web::payments::safe_interp_payments /pay {expr true} catalog_admin $backend
} -body {
    set created [$child eval {payments create_offer plan {Repair plan} 1305 usd month}]
    set retry [$child eval {payments create_offer plan {Repair plan} 1305 usd month}]
    set once [$child eval {payments create_offer single {Single ticket} 500 usd}]
    set order [$service checkout $uid plan]
    catch {$child eval {payments create_offer plan {Repair plan} 1400 usd month}} message conflict
    catch {$child eval {payments create_offer other Invalid 1.50 usd}} message invalid
    interp alias $child payments {} ::ttrek::web::payments::safe_interp_payments /pay {expr true} true $backend
    catch {$child eval {payments create_offer forbidden Bad 100 usd}} message denied
    list [dict get $created checkout_url] [expr {$created eq $retry}] [dict get $created product_id] \
        [dict get $created price_id] [dict get $once lookup_key] [dict exists $order id] [$stripe count prices create] \
        [dict get $conflict -errorcode] [dict get $invalid -errorcode] [dict get $denied -errorcode]
} -cleanup {interp delete $child; stop} -result {/pay/checkout/plan 1 prod_1 price_test1 single 1 2 {WEB PAYMENTS 409} {TTREK DATA 422} {TTREK DATA 403}}

test create-file-offer {file catalogs refuse provider writes} -setup start -body {
    catch {$service create_offer $uid example Example 100 usd} message options
    list [dict get $options -errorcode] [$stripe count prices create]
} -cleanup stop -result {{WEB PAYMENTS 409} 0}

test checkout-1 {GET creates local KSUIDs and duplicate Submit recovers the same authenticated object} -setup start -body {
    set order [dict get [$service checkout $uid credits-100] id]
    set setup [dict get [$service checkout $uid] id]
    set before [list [$stripe count payment_intents create] [$stripe count setup_intents create]]
    set first [$service submit $uid $order]
    set second [$service submit $uid $order]
    set saved [$service submit $uid $setup]
    set foreign [catch {$service submit [::ttrek::web::payments::new_id user] $order} msg opts]
    list $before [regexp {^checkout_[A-Za-z0-9]{27}$} $order] [expr {$first eq $second}] \
        [$stripe count payment_intents create] [dict get $saved mode] [dict get $opts -errorcode]
} -cleanup stop -result {{0 0} 1 1 1 setup {WEB PAYMENTS 404}}

foreach {profile settings expected} {default {} off_session override {stripe_usage on_session} on_session} {
    test setup-usage-$profile {SetupIntent creation uses the configured usage} -setup [list start $settings] -body {
        set order [dict get [$service checkout $uid] id]
        $service submit $uid $order
        dict get [$stripe get setup_intents [dict get [stored orders $order] remote]] usage
    } -cleanup stop -result $expected
}

test checkout-3ds-invalid {the challenge setting must be boolean} -setup start -body {
    ::ttrek::web::payments::prepare_mount -store [dict create -connection $db -tenant shop] \
        -config [dict replace $mountConfig request_three_d_secure challenge] -secret_config $keys
} -cleanup stop -returnCodes error -result {invalid request_three_d_secure}

foreach {profile settings expected} {default {} {} enabled {request_three_d_secure true} challenge} {
    test checkout-3ds-$profile {only interactive checkouts opt in to a challenge} -setup [list start $settings] -body {
        set result {}
        foreach offer {{} credits-100 monthly} {
            set order [dict get [$service checkout $uid $offer] id]
            $service submit $uid $order
            set params [$stripe create_params $order]
            if {$offer eq "monthly"} {
                lappend result [dict getdef $params {payment_settings[payment_method_options][card][request_three_d_secure]} {}]
            } else {
                lappend result [dict getdef $params {payment_method_options[card][request_three_d_secure]} {}]
            }
        }
        lassign [opt_in] customer job
        $service process
        lappend result [dict exists [$stripe create_params $job] {payment_method_options[card][request_three_d_secure]}]
    } -cleanup stop -result [list $expected $expected $expected 0]
}

test checkout-3ds-replay {lost responses retain the original challenge policy across config changes} -setup start -body {
    oo::objdefine $service method challenges {value} {
        my variable config
        dict set config request_three_d_secure $value
    }
    set result {}
    foreach enabled {true false} {
        $service challenges $enabled
        set id [dict get [$service order_checkout $uid 1299 usd] id]
        $service submit $uid $id
        update_fixture_order $id [dict create remote [::tpersist::db_null]] -expressions
        $service challenges [expr {!$enabled}]
        $service submit $uid $id
        lappend result [dict getdef [$stripe create_params $id] {payment_method_options[card][request_three_d_secure]} {}]
    }
    set result
} -cleanup stop -result {challenge {}}

test checkout-elements-methods {shop payments and saved cards use the Elements card allowlist} -setup start -body {
    set result {}
    foreach flow [list [$service order_checkout $uid 1299 usd] [$service checkout $uid]] {
        set id [dict get $flow id]
        $service submit $uid $id
        lappend result [dict get [$stripe create_params $id] {allowed_payment_method_types[]}]
        update_fixture_order $id [dict create remote [::tpersist::db_null]] -expressions
        $service submit $uid $id
    }
    set result
} -cleanup stop -result {card card}

test checkout-legacy-methods {an already submitted unbound checkout retains its original parameters} -setup start -body {
    set id [dict get [$service order_checkout $uid 1299 usd] id]
    update_fixture_order $id [dict create sent_at [clock seconds]]
    $service submit $uid $id
    dict exists [$stripe create_params $id] {allowed_payment_method_types[]}
} -cleanup stop -result 0

test checkout-hold {an expired stock hold cannot initiate a charge and can still be closed} -setup start -body {
    set id [dict get [$service order_checkout $uid 500 usd 1800] id]
    update_fixture_order $id [dict create created_at [expr {[clock seconds]-1800}]]
    catch {$service submit $uid $id} msg opts
    list [dict get $opts -errorcode] [$stripe count payment_intents create] [$service close_checkout $uid $id]
} -cleanup stop -result {{WEB PAYMENTS 409} 0 canceled}

test checkout-close-unused {closing an unused order is buyer-scoped, permanent and repeatable} -setup start -body {
    set order [dict get [$service order_checkout $uid 500 usd] id]
    catch {$service close_checkout other $order} msg foreign
    set closed [$service close_checkout $uid $order]
    catch {$service submit $uid $order} msg blocked
    list [dict get $foreign -errorcode] $closed [$service close_checkout $uid $order] \
        [$service payment_status $uid $order] [dict get $blocked -errorcode] [$stripe count payment_intents create]
} -cleanup stop -result {{WEB PAYMENTS 404} canceled canceled canceled {WEB PAYMENTS 409} 0}

test checkout-close-inflight {keep an uncertain submission pending until its actual provider state is known} -setup start -body {
    set order [dict get [$service order_checkout $uid 500 usd] id]
    $service submit $uid $order
    set remote [dict get [stored orders $order] remote]
    update_fixture_order $order [dict create remote [::tpersist::db_null]] -expressions
    set pending [$service close_checkout $uid $order]
    $service submit $uid $order
    set closed [$service close_checkout $uid $order]
    list $pending $closed [$service close_checkout $uid $order] [$stripe count payment_intents cancel] \
        [expr {$remote eq [dict get [stored orders $order] remote]}]
} -cleanup stop -result {processing canceled canceled 1 1}

test checkout-close-paid {success arriving before a cancellation fulfills the original payment} -setup start -body {
    set order [dict get [$service order_checkout $uid 500 usd] id]
    $service submit $uid $order
    set intent [$stripe get payment_intents [dict get [stored orders $order] remote]]
    dict set intent status succeeded
    $service webhook {*}[delivery $intent]
    list [$service close_checkout $uid $order] [$service close_checkout $uid $order] [$stripe count payment_intents cancel]
} -cleanup stop -result {succeeded succeeded 0}

test checkout-close-race {reconcile a successful confirmation racing the cancellation request} -setup start -body {
    set order [dict get [$service order_checkout $uid 500 usd] id]
    $service submit $uid $order
    oo::objdefine $stripe method payment_intents {action id args} {
        if {$action eq "cancel"} {
            my variable objects
            dict set objects payment_intents $id status succeeded
            return -code error -errorcode {STRIPE HTTP 400 req_test} "Intent already succeeded"
        }
        my unknown payment_intents $action $id {*}$args
    }
    list [$service close_checkout $uid $order] [dict get [stored orders $order] status]
} -cleanup stop -result {processing waiting}

test checkout-2 {changing the live price rejects the quote before creating an intent} -setup start -body {
    set order [dict get [$service checkout $uid credits-100] id]
    $stripe amount 1200
    catch {$service submit $uid $order} msg opts
    list [dict get $opts -errorcode] [$stripe count payment_intents create]
} -cleanup stop -result {{WEB PAYMENTS 409} 0}

test subscription-1 {first invoice confirmation, ownership and cancellation configuration} \
-setup {start {cancellation_modes {period_end immediate}}} -body {
    set step [$service submit $uid [dict get [$service checkout $uid monthly] id]]
    set id [string range [dict get $step client_secret] 7 end]
    set other [::ttrek::web::payments::new_id user]
    $service submit $other [dict get [$service checkout $other] id]
    catch {$service cancel $other $id immediate} msg opts
    set end [$service cancel $uid $id period_end]
    set now [$service cancel $uid $id immediate]
    list [dict get $step mode] [$stripe count payment_intents create] [dict get $opts -errorcode] \
        [dict get $end cancel_at_period_end] [dict get $now status]
} -cleanup stop -result {payment 0 {WEB PAYMENTS 404} 1 canceled}

test billing-1 {a disabled cancellation mode is rejected before contacting Stripe} -setup start -body {
    catch {$service cancel $uid sub_other immediate} msg opts
    list [dict get $opts -errorcode] [$stripe count subscriptions retrieve]
} -cleanup stop -result {{WEB PAYMENTS 403} 0}

test ledger-1 {signed payment, duplicate delivery, distinct event for same payment and idempotent debit} -setup start -body {
    set order [dict get [$service checkout $uid credits-100] id]
    $service submit $uid $order
    set obj [$stripe get payment_intents [dict get [stored orders $order] remote]]
    dict set obj status succeeded
    lassign [delivery $obj] bytes sig
    catch {$service webhook "$bytes " $sig} msg opts
    set invalid [dict get $opts -errorcode]
    $service webhook $bytes $sig
    $service webhook $bytes $sig
    $service webhook {*}[delivery $obj evt_another]
    set usage [::ttrek::web::payments::new_id use]
    set a [::ttrek::web::payments::spend_credits $service $uid 9 $usage]
    set b [::ttrek::web::payments::spend_credits $service $uid 9 $usage]
    list $invalid $a $b [llength [fixture_rows wp_events {id}]] \
        [llength [fixture_rows wp_ledger {id}]]
} -cleanup stop -result {{STRIPE WEBHOOK SIGNATURE} 91 91 2 2}

test hosted-invoice-retry {repeated success after a lost attachment response issues one paid invoice and credits once} -setup start -body {
    set order [dict get [$service checkout $uid credits-100] id]
    $service submit $uid $order
    set pi [dict get [stored orders $order] remote]
    set obj [dict replace [$stripe get payment_intents $pi] status succeeded latest_charge ch_settled]
    $stripe put payment_intents $obj
    $stripe put charges [dict create id ch_settled customer [dict get $obj customer] payment_intent $pi amount 1000 currency usd status succeeded]
    set event [delivery $obj]
    $stripe behavior attach_timeout
    catch {$service webhook {*}$event} msg opts
    set credited [$service balance $uid]
    $service webhook {*}$event
    $service webhook {*}[delivery $obj evt_another]
    set invoice [dict get [stored orders $order] invoice_id]
    set urls {}
    foreach resource {invoices payment_intents charges transactions} {
        set row [lindex [dict get [$service history $uid $resource] rows] 0]
        lappend urls [dict get $row document_url]
        if {[dict get $row document_label] ne "view_invoice_and_receipt"} {error "wrong document label"}
    }
    list [dict get $opts -errorcode] $credited [$service balance $uid] [dict get [stored orders $order] invoice_issued] \
        [$stripe count payment_intents create] [$stripe count invoices create] [$stripe count invoice_items create] \
        [$stripe count invoices attach_payment] [expr {[lsort -unique $urls] eq "https://invoice.stripe.com/i/acct_fixture/$invoice"}]
} -cleanup stop -result {{STRIPE TRANSPORT} 100 100 1 1 1 1 1 1}

test invoice-recover-draft {polling waits for signed settlement and webhook replay recovers the original Stripe draft} -setup start -body {
    set order [dict get [$service order_checkout $uid 1200 usd] id]
    $service submit $uid $order
    set pi [dict get [stored orders $order] remote]
    set obj [dict replace [$stripe get payment_intents $pi] status succeeded]
    $stripe put payment_intents $obj
    $stripe behavior invoice_create_timeout
    set state [$service payment_status $uid $order]
    catch {$service webhook {*}[delivery $obj]}
    update_fixture_order $order [dict create invoice_started_at [expr {[clock seconds] - 90000}]]
    $service webhook {*}[delivery $obj]
    list $state [dict get [stored orders $order] invoice_issued] [$stripe count invoices create] [$stripe count invoices list] \
        [$stripe count payment_intents create] [$stripe count invoices attach_payment]
} -cleanup stop -result {processing 1 1 1 1 1}

test invoice-resume-email-less-order {reuse a pending draft and expose its paid invoice URL without emailing or charging again} -setup start -body {
    set order [dict get [$service order_checkout $uid 1200 usd] id]
    $service submit $uid $order
    set pi [dict get [stored orders $order] remote]
    set obj [dict replace [$stripe get payment_intents $pi] status succeeded]
    set customer [dict get $obj customer]
    update_fixture_order $order [dict create invoice_started_at [clock seconds]]
    $stripe put invoices [dict create id in_pending customer $customer metadata [list web_payments_order $order] \
        status draft collection_method send_invoice currency usd total 1200 amount_due 1200 amount_remaining 1200 lines {data {{id il_paid}}}]
    $service webhook {*}[delivery $obj]
    set invoice [$stripe get invoices in_pending]
    set row [lindex [dict get [$service history $uid invoices] rows] 0]
    list [dict getdef [$stripe get customers $customer] email {}] [dict get $invoice collection_method] [dict get $invoice status] \
        [dict get $row document_url] [$stripe count invoices create] [$stripe count invoice_items create] \
        [$stripe count invoices send] [$stripe count invoices pay] [$stripe count payment_intents create]
} -cleanup stop -result {{} charge_automatically paid https://invoice.stripe.com/i/acct_fixture/in_pending 0 0 0 0 1}

test refund-event-cache {a refund webhook refreshes the customer's payment and charge during an outage} -setup {
    start
    $stripe existing cus_refund
    $service link_customer $uid cus_refund
    set charge {id ch_refund customer cus_refund payment_intent pi_refund amount 1200 currency usd status succeeded}
    $stripe put charges $charge
    $stripe put payment_intents [dict create id pi_refund customer cus_refund latest_charge ch_refund amount 1200 currency usd status succeeded]
    $stripe put refunds {id re_new charge ch_refund amount 500 created 1704067200 status succeeded currency usd}
} -body {
    $service webhook {*}[signed_delivery {id {S re_new} object {S refund} charge {S ch_refund}} evt_refund refund.updated]
    $stripe behavior offline
    set result {}
    foreach resource {charges transactions} {
        set page [$service history $uid $resource]
        set refund [lindex [dict get [lindex [dict get $page rows] 0] refunds] 0]
        lappend result [dict get $page cached] [dict get $refund id]
    }
    set result
} -cleanup stop -result {1 re_new 1 re_new}

foreach mode {receipt off} {
    test issue-invoice-$mode {only hosted-invoice orders issue invoices on settlement} -setup {
        start [list stripe_document_link_mode $mode]
    } -body {
        set order [dict get [$service order_checkout $uid 1200 usd] id]
        $service submit $uid $order
        set obj [$stripe get payment_intents [dict get [stored orders $order] remote]]
        $service webhook {*}[delivery [dict replace $obj status succeeded]]
        list [dict get [stored orders $order] status] [$stripe count invoices create]
    } -cleanup stop -result {paid 0}
}

test hosted-invoice-reload {a successful automatic reload has exactly one paid hosted invoice} -setup start -body {
    lassign [opt_in] customer job
    $service process
    set pi [$stripe get payment_intents [dict get [stored orders $job] remote]]
    $service webhook {*}[delivery $pi]
    $service webhook {*}[delivery $pi evt_again]
    set order [stored orders $job]
    list [dict get $order invoice_description] [dict get $order invoice_issued] [$stripe count payment_intents create] \
        [$stripe count invoices create] [dict get [$stripe get invoices [dict get $order invoice_id]] status]
} -cleanup stop -result {{Automatic reload · 100 credits} 1 1 1 paid}

test transaction-pagination {linked charges never duplicate a payment across independent Stripe page boundaries} -setup {
    start {stripe_document_link_mode off}
    $stripe existing cus_pages
    $service link_customer $uid cus_pages
    for {set n 1} {$n <= 27} {incr n} {
        set obj [dict create amount 1000 currency usd status succeeded customer cus_pages created $n]
        if {$n % 3 == 0} {
            $stripe put charges [dict merge $obj [list id ch_$n]]
        } else {
            $stripe put payment_intents [dict merge $obj [list id pi_$n]]
            $stripe put charges [dict merge $obj [list id ch_$n payment_intent pi_$n]]
        }
    }
} -body {
    set after {}
    set ids {}
    set pages {}
    while {1} {
        set page [$service history $uid transactions $after]
        lappend pages [llength [dict get $page rows]]
        foreach row [dict get $page rows] {lappend ids [dict get $row id]}
        set after [dict get $page next]
        if {$after eq {}} break
    }
    set expected {}
    for {set n 27} {$n > 0} {incr n -1} {lappend expected [expr {$n % 3 == 0 ? "ch_$n" : "pi_$n"}]}
    list $pages [expr {$ids eq $expected}]
} -cleanup stop -result {{10 10 7} 1}

test ledger-2 {wrong amount rolls back the receipt and credit grant} -setup start -body {
    set order [dict get [$service checkout $uid credits-100] id]
    $service submit $uid $order
    set obj [$stripe get payment_intents [dict get [stored orders $order] remote]]
    dict set obj status succeeded
    dict set obj amount_received 1
    catch {$service webhook {*}[delivery $obj]} msg opts
    list [dict get $opts -errorcode] [$service balance $uid] [llength [fixture_rows wp_events {id}]]
} -cleanup stop -result {{WEB PAYMENTS 409} 0 0}

test reload-1 {bulk and targeted scheduling, overlapping workers and duplicate fulfillment} -setup start -body {
    lassign [opt_in] customer job
    set other [::ttrek::web::payments::schedule_reloads $service]
    $stripe during [list ::ttrek::web::payments::process_reloads $service -customer_id $customer]
    set result [::ttrek::web::payments::process_reloads $service -limit 5]
    set obj [$stripe get payment_intents [dict get [stored orders $job] remote]]
    $service webhook {*}[delivery $obj]
    set usage [::ttrek::web::payments::new_id use]
    $service spend $uid 91 $usage
    set next [$service schedule -customer_id $customer]
    list $other [dict get $result $job] [$stripe count payment_intents create] [$service balance $uid] \
        [regexp {^reload_[A-Za-z0-9]{27}$} $next] [expr {$job ne $next}]
} -cleanup stop -result {{} waiting 1 9 1 1}

test reload-2 {opt-out after scheduling cancels the unsent charge} -setup start -body {
    lassign [opt_in] customer job
    $service preferences $uid 0
    set result [$service process -user_id $uid]
    list [dict get $result $job] [$stripe count payment_intents create]
} -cleanup stop -result {skipped 0}

test reload-3 {uncertain Stripe response retries with the original intent and the original terms} -setup start -body {
    lassign [opt_in] customer job
    $stripe behavior timeout
    set first [$service process]
    update_fixture_order $job {lease_until 0}
    set next [$service process]
    set obj [$stripe get payment_intents [dict get [stored orders $job] remote]]
    $service webhook {*}[delivery $obj]
    list [dict get $first $job] [dict get $next $job] [$service balance $uid] [$stripe count payment_intents create]
} -cleanup stop -result {retry waiting 100 2}

foreach {behavior state} {decline failed action action_required} {
    test reload-$behavior {off-session failures pause automatic charges} -setup start -body {
        lassign [opt_in] customer job
        $stripe behavior $behavior
        set result [$service process]
        set account [lindex [fixture_rows wp_accounts {enabled,notice}] 0]
        list [dict get $result $job] [dict get $account enabled] [expr {[dict get $account notice] ne ""}] \
            [$service balance $uid] [$service schedule_many]
    } -cleanup stop -result [list $state 0 1 0 {}]
}

test encryption-1 {customer/card references and cached card displays are encrypted and context bound} -setup start -body {
    lassign [opt_in] customer job
    set history [$service history $uid payment_methods]
    set account [lindex [fixture_rows wp_accounts {*}] 0]
    set consent [lindex [fixture_rows wp_consents {method}] 0]
    set cache [lindex [fixture_rows wp_billing {summary,external_id}] 0]
    oo::objdefine $service export Unseal
    list [dict get $account customer] [dict get $consent method] [dict get [lindex [dict get $history rows] 0] label] \
        [string match {*4242*} $cache] [catch {$service Unseal {customer other_account} [dict get $account customer]}]
} -cleanup stop -match regexp -result {^(?!.*(cus_test|pm_fixture)).*Visa •••• 4242.* 0 1$}

test profiles-1 {minimal, full, custom profiles and invalid field names} -body {
    list [::ttrek::web::payments::checkout_fields {checkout_fields minimal}] \
        [::ttrek::web::payments::checkout_fields {checkout_fields full}] \
        [::ttrek::web::payments::checkout_fields {checkout_fields custom custom_fields {email country}}] \
        [catch {::ttrek::web::payments::checkout_fields {checkout_fields custom custom_fields card_number}}]
} -result {postal_code {name line1 line2 city state postal_code country} {email country} 1}

test existing-customer {link an existing Stripe customer once without issuing a second customer} -setup start -body {
    $stripe existing cus_existing
    ::ttrek::web::payments::link_customer $service $uid cus_existing
    set step [$service submit $uid [dict get [$service checkout $uid] id]]
    set intent [$stripe get setup_intents [string range [dict get $step client_secret] 7 end]]
    catch {::ttrek::web::payments::link_customer $service [::ttrek::web::payments::new_id user] cus_existing} msg opts
    list [dict get $intent customer] [$stripe count customers create] [dict get $opts -errorcode]
} -cleanup stop -result {cus_existing 0 {WEB PAYMENTS 409}}

test reload-window {an ambiguous submission outside the retry window is held without a second charge} -setup start -body {
    lassign [opt_in] customer job
    $stripe behavior timeout
    $service process
    update_fixture_order $job [dict create lease_until 0 sent_at [expr {[clock seconds]-86400}]]
    set result [$service process]
    list [dict get $result $job] [$stripe count payment_intents create] [$service schedule -customer_id $customer]
} -cleanup stop -result {review 1 {}}

test reload-two-workers {two tpersist connections cannot charge the same low-balance episode} -setup {
    set temp [file tempfile databasePath]
    close $temp
    start {} $databasePath
    set otherDb [::tpersist::db_connect -database $databasePath -autobegin 0]
    set other [::ttrek::web::payments::prepare_mount -store [dict create -tenant shop -connection $otherDb] \
        -config $mountConfig -secret_config $keys]
    set otherStripe [TestStripe new]
    use_fixture $other $otherStripe
} -body {
    lassign [opt_in] customer job
    $stripe during [list apply {{other customer} {
        set ::overlap [list [$other schedule_many] [$other process -customer_id $customer]]
    }} $other $customer]
    set first [$service process]
    list [dict get $first $job] $::overlap [$otherStripe count payment_intents create] [$stripe count payment_intents create]
} -cleanup {
    $other destroy
    ::tpersist::db_disconnect $otherDb
    stop
    file delete $databasePath
} -result {waiting {{} {}} 0 1}

test debit-mysql-snapshot {a competing debit can be retried after its transaction becomes visible} -constraints mysql -setup {
    set tenant [::ttrek::web::payments::new_id tenant]
    set uid [::ttrek::web::payments::new_id user]
    set reference [::ttrek::web::payments::new_id use]
    set options [dict replace $::env(WEB_PAYMENTS_TEST_MYSQL) -isolation repeatableread]
    foreach worker {reader writer} {
        set conn($worker) [::tpersist::db_connect_config [dict create db_dialect mysql mysql $options]]
        if {$worker eq "reader"} {::ttrek::web::payments::initdb $conn($worker)}
        set workerService($worker) [::ttrek::web::payments::prepare_mount -store [dict create -tenant $tenant -connection $conn($worker)] \
            -config {stripe_publishable_key pk_test_fixture} -secret_config $keys]
    }
    $workerService(writer) balance $uid
    set credit [::tpersist::db_values [::tpersist::db_update wp_accounts] {balance 10}]
    ::tpersist::db_execute $conn(writer) [::tpersist::db_where $credit -expr {tenant=:tenant AND uid=:uid}] \
        -params [dict create tenant [list $tenant test] uid $uid]
} -body {
    ::tpersist::db_begin $conn(reader)
    try {
        set before [$workerService(reader) balance $uid]
        set after [$workerService(writer) spend $uid 3 $reference]
        catch {$workerService(reader) spend $uid 3 $reference} message opts
    } finally {::tpersist::db_rollback $conn(reader)}
    list $before $after [dict get $opts -errorcode] [$workerService(reader) spend $uid 3 $reference]
} -cleanup {
    foreach table {wp_ledger wp_accounts} {
        set cleanup [::tpersist::db_where [::tpersist::db_delete $table] -expr {tenant=:tenant}]
        ::tpersist::db_execute $conn(writer) $cleanup -params [dict create tenant [list $tenant test]]
    }
    foreach worker {reader writer} {
        $workerService($worker) destroy
        ::tpersist::db_disconnect $conn($worker)
    }
    unset conn workerService
} -result {10 7 {TDBC CONSTRAINT_VIOLATION 23000 MYSQL 1062} 7}

test retry-invoice {the buyer confirms the existing failed invoice and waits for signed settlement} -setup start -body {
    $stripe existing cus_retry
    $service link_customer $uid cus_retry
    set now [clock seconds]
    set invoice {id in_retry object invoice customer cus_retry currency usd status open total 1200 amount_remaining 1200
        amount_due 1200 attempt_count 1 billing_reason subscription_cycle collection_method charge_automatically
        number INV-105 hosted_invoice_url https://invoice.stripe.com/i/fixture}
    dict set invoice created $now
    $stripe put invoices [dict merge $invoice {livemode 0 confirmation_secret {client_secret original_secret}}]
    set payload [lindex [::ttrek::web::payments::strings $invoice] 1]
    $service webhook {*}[signed_delivery $payload evt_created invoice.created $now]
    set backend [list apply {{svc uid op args} {$svc $op $uid {*}$args}} $service $uid]
    set pay [list ::ttrek::web::payments::safe_interp_payments /billing {expr true} true $backend]
    set initial [lindex [dict get [$service billing_summary $uid] sections invoices rows] 0]
    if {[dict exists $initial payable_record] || [dict exists $initial hosted_invoice_url]} {error "Invoice exposed an early action or hosted URL"}
    set failed [signed_delivery $payload evt_failed invoice.payment_failed $now]
    $service webhook {*}$failed
    $service webhook {*}$failed
    set summary [$service billing_summary $uid]
    set record [dict get [lindex [dict get $summary sections invoices rows] 0] payable_record]
    set before [$stripe call_count]
    set order [dict get [{*}$pay pay_invoice $record] id]
    set checkout [$service checkout_details $uid $order]
    catch {$service pay_invoice other $record} msg foreign
    if {[dict get $checkout mode] ne "payment" || [dict get $checkout terms amount] != 1200 ||
        [dict get $foreign -errorcode] ne {WEB PAYMENTS 404} || [$stripe call_count] != $before} {error "Invalid local invoice reservation"}
    set step [$service submit $uid $order]
    set same [$service submit $uid $order]
    set before [$stripe call_count]
    set status [$service payment_status $uid $order]
    set local [expr {[$stripe call_count] == $before}]
    $service webhook {*}[signed_delivery $payload evt_manual_repeat invoice.payment_failed $now]
    if {[$service payment_status $uid $order] ne "failed"} {error "A failed retry did not end the wait"}
    $service submit $uid $order
    if {[$service payment_status $uid $order] ne "processing"} {error "A new retry reused the previous decline"}
    dict set payload status {S paid}
    dict set payload amount_remaining {N 0}
    $service webhook {*}[signed_delivery $payload evt_paid invoice.paid $now]
    dict set payload status {S open}
    dict set payload amount_remaining {N 1200}
    $service webhook {*}[signed_delivery $payload evt_old invoice.updated $now]
    set summary [$service billing_summary $uid]
    set current [lindex [dict get $summary sections invoices rows] 0]
    list [dict get $step client_secret] [expr {$step eq $same}] $status $local [$service payment_status $uid $order] \
        [dict exists $current payable_record] [llength [dict get $summary sections payment_failures rows]] [$stripe count payment_intents create]
} -cleanup stop -result {original_secret 1 processing 1 succeeded 0 1 0}

test buyer-action-access {buyer operations require authenticated writes and narrow typed arguments} -body {
    set target ::ttrek::web::payments::safe_interp_payments
    set card bill_000000000000000000000000001
    set quote [string repeat a 64]
    foreach args [list [list pay_invoice $card] [list open_document $card] confirm_reload \
        {cancel_subscription sub_123 keep} [list switch_plan sub_123 monthly $quote] {reload_preferences 0}] {
        catch {$target /billing {expr true} account_read list {*}$args} msg opts
        if {[dict get $opts -errorcode] ne {TTREK DATA 403}} {error "GET permitted $args"}
    }
    foreach args {{pay_invoice in_untrusted} {confirm_reload other} {cancel_subscription sub_123 invalid}
        {switch_plan sub_123 monthly stale} {reload_preferences 1 10 junk pm_other yes}} {
        catch {$target /billing {expr true} true list {*}$args} msg opts
        if {[dict get $opts -errorcode] ne {TTREK DATA 422}} {error "Invalid arguments accepted"}
    }
    list [$target /billing {expr true} true list cancel_subscription sub_123 period_end] \
        [$target /billing {expr true} true list confirm_reload]
} -result {{cancel_subscription sub_123 period_end} confirm_reload}

source [file join $root tests http.test]
source [file join $root tests subscriptions.test]
set failures $::tcltest::numTests(Failed)
::tcltest::cleanupTests
exit [expr {$failures>0}]
