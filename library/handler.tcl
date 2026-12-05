namespace eval ::ttrek::web::payments {}

proc ::ttrek::web::payments::validate_offer {key nickname amount currency interval {group {}}} {
    if {![regexp {^[A-Za-z0-9_-]{1,128}$} $key] || [string trim $nickname] eq {} ||
        [string length $nickname] > 128 || ![string is print -strict $nickname] ||
        ![regexp {^[1-9][0-9]{0,7}$} $amount] || ![regexp {^[a-z]{3}$} $currency] ||
        $interval ni {{} day week month year} ||
        ($group ne {} && ($interval eq {} || ![regexp {^[A-Za-z0-9_-]{1,128}$} $group]))} {
        return -code error -errorcode {TTREK DATA 422} "Invalid offer lookup key, nickname, amount, currency, interval or subscription group."
    }
}

# Bind the authenticated buyer before exposing the read-only group lookup.
proc ::ttrek::web::payments::read_group {service uid operation group} {
    if {$operation ne "group_status"} {error "Unknown billing read operation"}
    $service group_status $uid $group
}

proc ::ttrek::web::payments::safe_interp_payments {prefix available allowed backend operation args} {
    if {$operation eq "availability"} {
        if {[llength $args]} {return -code error -errorcode {TTREK DATA 422} "Expected payments availability without arguments."}
        return [{*}$available]
    }
    set checkoutActions {}
    if {[dict exists $allowed checkout_actions]} {
        set checkoutActions [dict get $allowed checkout_actions]
        set allowed [dict get $allowed access]
    }
    if {$operation in {checkout_submit checkout_recover}} {
        if {$operation ni $checkoutActions} {throw {TTREK DATA 403} "Checkout operation unavailable."}
        lassign $args checkout option
        if {![regexp {^checkout_[A-Za-z0-9]{27}$} $checkout]} {throw {TTREK DATA 422} "Invalid checkout ID."}
        if {$operation eq "checkout_submit"} {
            if {[llength $args] ni {1 2} || ![regexp {^(bill_[A-Za-z0-9]{27})?$} $option]} {
                throw {TTREK DATA 422} "Expected a checkout ID and optional saved card ID."
            }
        } elseif {[llength $args] != 2 || ![string is boolean -strict $option]} {
            throw {TTREK DATA 422} "Expected a checkout ID and a cancellation flag."
        }
        tailcall {*}$backend $operation {*}$args
    }
    if {$operation eq "create_offer"} {
        if {$allowed ne "catalog_admin"} {
            return -code error -errorcode {TTREK DATA 403} "Catalog changes require an administrator POST."
        }
        if {[llength $args] ni {4 5 6}} {
            return -code error -errorcode {TTREK DATA 422} "Expected lookup_key nickname amount currency ?interval? ?subscription_group?."
        }
        lassign $args key nickname amount currency interval group
        validate_offer $key $nickname $amount $currency $interval $group
        set offer [{*}$backend create_offer $key $nickname $amount $currency $interval $group]
        return [dict replace $offer checkout_url $prefix/checkout/$key]
    }
    if {$operation eq "group_status" && ($allowed in {account_read catalog_admin} || [string is true -strict $allowed])} {
        if {[llength $args] != 1 || ![regexp {^[A-Za-z0-9_-]{1,128}$} [lindex $args 0]]} {
            return -code error -errorcode {TTREK DATA 422} "Expected a subscription group."
        }
        return [{*}$backend group_status [lindex $args 0]]
    }
    if {$allowed ne "catalog_admin" && ![string is true -strict $allowed]} {return -code error -errorcode {TTREK DATA 403} "Payments require a signed-in same-origin POST on the current preview."}
    switch -- $operation {
        order_checkout {
            lassign $args amount currency
            if {[llength $args] != 2 || ![regexp {^[1-9][0-9]{0,7}$} $amount] || ![regexp {^[a-z]{3}$} $currency]} {
                return -code error -errorcode {TTREK DATA 422} "Expected a positive minor-unit amount and a lowercase currency."
            }
            set order [{*}$backend order_checkout $amount $currency]
            set id [dict get $order id]
            return [dict create id $id checkout_url $prefix/orders/$id]
        }
        payment_status - close_checkout {
            if {[llength $args] != 1 || ![regexp {^checkout_[A-Za-z0-9]{27}$} [lindex $args 0]]} {
                return -code error -errorcode {TTREK DATA 422} "Expected a checkout ID."
            }
            return [{*}$backend $operation [lindex $args 0]]
        }
        default {return -code error -errorcode {TTREK DATA 400} "Unknown payments operation."}
    }
}

package provide ttrek-web-payments::handler 1.3
