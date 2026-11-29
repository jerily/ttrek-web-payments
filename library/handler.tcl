namespace eval ::ttrek::web::payments {}

proc ::ttrek::web::payments::validate_offer {key nickname amount currency interval} {
    if {![regexp {^[A-Za-z0-9_-]{1,128}$} $key] || [string trim $nickname] eq {} ||
        [string length $nickname] > 128 || ![string is print -strict $nickname] ||
        ![regexp {^[1-9][0-9]{0,7}$} $amount] || ![regexp {^[a-z]{3}$} $currency] ||
        $interval ni {{} day week month year}} {
        return -code error -errorcode {TTREK DATA 422} "Invalid offer lookup key, nickname, amount, currency or interval."
    }
}

proc ::ttrek::web::payments::safe_interp_payments {prefix available allowed backend operation args} {
    if {$operation eq "availability"} {
        if {[llength $args]} {return -code error -errorcode {TTREK DATA 422} "Expected payments availability without arguments."}
        return [{*}$available]
    }
    if {$operation eq "create_offer"} {
        if {$allowed ne "catalog_admin"} {
            return -code error -errorcode {TTREK DATA 403} "Catalog changes require an administrator POST."
        }
        if {[llength $args] ni {4 5}} {
            return -code error -errorcode {TTREK DATA 422} "Expected lookup_key nickname amount currency ?interval?."
        }
        lassign $args key nickname amount currency interval
        validate_offer $key $nickname $amount $currency $interval
        set offer [{*}$backend create_offer $key $nickname $amount $currency $interval]
        return [dict replace $offer checkout_url $prefix/checkout/$key]
    }
    if {$allowed ne "catalog_admin" && !$allowed} {return -code error -errorcode {TTREK DATA 403} "Payments require a signed-in same-origin POST on the current preview."}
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

package provide ttrek-web-payments::handler 1.0
