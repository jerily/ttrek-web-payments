# Bind app billing operations to the active account and transaction.
proc ::ttrek::web::payments::payment_settled {appWrite settlePayment app uid checkout} {
    set manifest [dict get $app manifest]
    if {![dict exists $manifest paymentSettled] && ![dict exists $manifest mounts ttrek-web-shop]} {return}
    set buyer [dict create id $uid]
    set deliver [list {*}$settlePayment $manifest $buyer $checkout]
    set result [{*}$appWrite $app $buyer [list ::ttrek::web::payments::record_receipt $deliver $checkout]]
    if {[dict get $result statusCode] != 200} {error "Could not settle application order"}
}

# Commit the receipt and generated fulfillment handler in one app transaction.
proc ::ttrek::web::payments::record_receipt {deliver checkout scope db accountSchema persist} {
    set receipts [::tpersist::db_define_table ttrek_app_payment_receipts {checkout {type varchar length 255 primary_key true}} {*}$scope]
    ::tpersist::db_create_table $db $receipts -if_not_exists true
    set insert [::tpersist::db_values [::tpersist::db_insert $receipts] [dict create checkout $checkout]]
    set insert [::tpersist::db_on_conflict $insert checkout {}]
    if {[llength [dict get [::tpersist::db_execute $db [::tpersist::db_returning $insert checkout]] rows]]} {
        {*}$deliver $persist
    }
    return {statusCode 200}
}

proc ::ttrek::web::payments::finish_response {auth request response} {
    if {[dict get $response statusCode] == 401 && [dict get $request method] eq "GET"} {
        set response [::ttrek::web::user::sign_in_redirect $auth $request]
    }
    if {[dict exists $response headers content-security-policy]} {
        dict set response packageCsp [dict get $response headers content-security-policy]
    }
    return $response
}

oo::class create ::ttrek::web::payments::BillingRequest {
    variable factory checkoutFactory uid service current openDatabase fail checkoutDb checkoutService
    constructor {databaseCommand currentCommand failCommand prepare prepareCheckout buyer metadata} {
        set factory $prepare
        set checkoutFactory $prepareCheckout
        set uid $buyer
        set openDatabase $databaseCommand
        set current [list {*}$currentCommand $metadata]
        set fail $failCommand
    }
    destructor {
        if {[info exists service]} {$service destroy}
        if {[info exists checkoutService]} {$checkoutService destroy}
        if {[info exists checkoutDb]} {::tpersist::db_disconnect $checkoutDb}
    }
    method CheckoutStore {} {
        if {![info exists checkoutDb]} {set checkoutDb [{*}$openDatabase]}
        if {![info exists checkoutService]} {set checkoutService [{*}$checkoutFactory $checkoutDb]}
        return $checkoutService
    }
    method call {operation args} {
        if {$operation eq "create_offer" && ![{*}$current]} {
            {*}$fail 409 "Reopen the current app to publish offers."
        }
        try {
            if {$operation in {checkout_submit confirm_reload cancel_subscription switch_plan reload_preferences open_document}} {
                if {[info exists service]} {{*}$fail 409 "Commit other billing changes before submitting a checkout."}
                if {![{*}$current]} {{*}$fail 409 "The app has changed. Open its current revision to save."}
                set target [expr {$operation eq "checkout_submit" ? "submit" : $operation}]
                return [[my CheckoutStore] $target $uid {*}$args]
            }
            set read [expr {$operation in {catalog saved_cards billing_summary checkout_details group_status}}]
            if {$read && $checkoutFactory ne {} && ![info exists service]} {
                return [::ttrek::web::payments::read_account [my CheckoutStore] $uid $operation {*}$args]
            }
            if {![info exists service]} {set service [{*}$factory]}
            if {$read} {return [::ttrek::web::payments::read_account $service $uid $operation {*}$args]}
            return [$service $operation $uid {*}$args]
        } trap {WEB PAYMENTS} {message opts} {
            {*}$fail [lindex [dict get $opts -errorcode] 2] $message
        } trap STRIPE {message opts} {
            {*}$fail 422 "Billing could not verify the payment. Try again."
        }
    }
}

proc ::ttrek::web::payments::bind_handler {openDatabase current fail binding attachAccounts auth meta prefix settings method identity availability} {
    set platform [dict create openDatabase $openDatabase current $current fail $fail binding $binding attachAccounts $attachAccounts]
    set reader {}
    set buyer [dict getdef $identity id {}]
    if {$method eq "GET" && $auth ne {} && $buyer ne {}} {
        set db [dict get $auth -store -connection]
        set schema {}
        if {[::tpersist::db_dialect $db] eq "postgresql"} {
            set schema [dict get [lindex [::tpersist::_raw $db {SELECT current_schema() AS name}] 0] name]
        }
        set reader [list ::ttrek::web::payments::handler_read $platform $auth $meta $prefix $settings $db $schema $buyer]
    }
    return [dict create read [list $availability [expr {$reader eq {} ? false : "account_read"}] $reader] \
        writer [list ::ttrek::web::payments::bind_writer $platform $auth $meta $prefix $settings $buyer $availability]]
}

proc ::ttrek::web::payments::bind_writer {platform auth meta prefix settings buyer availability permission grants capabilities db accountSchema} {
    set access [expr {$permission eq "payments.publish" && [::ttrek::web::user::permission_granted $grants payments.publish] ? "catalog_admin" : true}]
    if {"checkout_submit" in $capabilities} {set access [dict create access $access checkout_actions checkout_submit]}
    set factory [list ::ttrek::web::payments::handler_service $platform $auth $meta $prefix $settings]
    set payment [BillingRequest new [dict get $platform openDatabase] [dict get $platform current] [dict get $platform fail] \
        [list {*}$factory $db $accountSchema] [list ::ttrek::web::payments::checkout_connection $factory] $buyer $meta]
    return [dict create binding [list $availability $access [list $payment call]] release [list $payment destroy]]
}

proc ::ttrek::web::payments::checkout_connection {factory db} {
    # This separate connection already points at the tenant's account database.
    {*}$factory $db {} true
}

proc ::ttrek::web::payments::unavailable {} {
    return {Checkout is temporarily unavailable. Please try again later.}
}

proc ::ttrek::web::payments::handler_service {platform auth meta prefix settings db schema {dedicated false}} {
    set binding [{*}[dict get $platform binding] $meta ttrek-web-payments $prefix]
    if {![dict get $binding available]} {
        {*}[dict get $platform fail] 503 [unavailable]
    }
    set store [dict get $auth -store]
    if {!$dedicated && $db ne [dict get $store -connection]} {
        set schema [{*}[dict get $platform attachAccounts] $db]
    }
    dict set store -connection $db
    package require ttrek-web-payments
    return [prepare_mount -store $store -prefix $prefix -table_schema $schema \
        -config [dict merge $settings [dict get $binding config]] -secret_config [dict get $binding secret_config]]
}

proc ::ttrek::web::payments::handler_read {platform auth meta prefix settings db schema buyer operation args} {
    set service [handler_service $platform $auth $meta $prefix $settings $db $schema]
    try {
        read_account $service $buyer $operation {*}$args
    } trap {WEB PAYMENTS} {message opts} {
        {*}[dict get $platform fail] [lindex [dict get $opts -errorcode] 2] $message
    } finally {$service destroy}
}

proc ::ttrek::web::payments::browser_policy {availability} {
    set origins {}
    if {![catch {{*}$availability} connected] && $connected} {
        set origins [document_origins]
    }
    return [dict create bundles stripe-js formOrigins $origins]
}
