namespace eval ::ttrek::web::payments {}

proc ::ttrek::web::payments::safe_interp_payments {prefix available allowed backend operation args} {
    if {$operation eq "availability"} {
        if {[llength $args]} {return -code error -errorcode {TTREK DATA 422} "Expected payments availability without arguments."}
        return [{*}$available]
    }
    if {!$allowed} {return -code error -errorcode {TTREK DATA 403} "Payments require a signed-in same-origin POST on the current preview."}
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
