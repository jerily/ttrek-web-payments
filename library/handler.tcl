namespace eval ::ttrek::web::payments {}

proc ::ttrek::web::payments::valid_card_expiry {id month year} {
    if {![regexp {^bill_[A-Za-z0-9]{27}$} $id] || ![regexp {^(0?[1-9]|1[0-2])$} $month] ||
        ![regexp {^[1-9][0-9]{3}$} $year]} {return 0}
    set expiry [format "%s%02d" $year [scan $month %d]]
    expr {$expiry >= [clock format [clock seconds] -gmt 1 -format %Y%m]}
}

proc ::ttrek::web::payments::validate_offer {key nickname amount currency interval {group {}}} {
    if {![regexp {^[A-Za-z0-9_-]{1,128}$} $key] || [string trim $nickname] eq {} ||
        [string length $nickname] > 128 || ![string is print -strict $nickname] ||
        ![regexp {^[1-9][0-9]{0,7}$} $amount] || ![regexp {^[a-z]{3}$} $currency] ||
        $interval ni {{} day week month year} ||
        ($group ne {} && ($interval eq {} || ![regexp {^[A-Za-z0-9_-]{1,128}$} $group]))} {
        return -code error -errorcode {TTREK DATA 422} "Invalid offer lookup key, nickname, amount, currency, interval or subscription group."
    }
}

# Only these account reads may reach the backend through a GET.
proc ::ttrek::web::payments::read_account {service uid operation args} {
    switch -- $operation {
        catalog {return [$service stored_offers $uid]}
        saved_cards - billing_summary - checkout_details {return [$service $operation $uid {*}$args]}
        group_status {tailcall ::ttrek::web::payments::read_group $service $uid $operation {*}$args}
        default {error "Unknown billing read operation"}
    }
}

proc ::ttrek::web::payments::read_group {service uid operation group} {
    if {$operation ne "group_status"} {error "Unknown billing read operation"}
    $service group_status $uid $group
}

# Form values come from the same stored account and catalog shown to the buyer.
proc ::ttrek::web::payments::reload_form {prefix summary offers} {
    set packs {}
    foreach offer [dict values $offers] {
        if {[dict exists $offer reload_pack]} {lappend packs [dict filter $offer key name credits amount currency reload_pack]}
    }
    set cards {}
    foreach row [dict getdef $summary sections payment_methods rows {}] {
        if {[dict get $row type] eq "card"} {
            lappend cards [dict filter $row key id label saved_card]
        }
    }
    return [dict merge [dict filter $summary key automatic enabled minimum agreement] \
        [dict create action $prefix/auto-reload packs $packs cards $cards]]
}

proc ::ttrek::web::payments::safe_interp_payments {prefix available allowed backend operation args} {
    # Native routes and jobs bind one business operation and its authenticated arguments.
    # Application aliases never receive this grant or a provider client.
    if {[dict exists $allowed bound_operation]} {
        if {$operation ne [dict get $allowed bound_operation] || $operation ni {
            checkout_submit close_checkout create_offer update_card_expiry open_document
            switch_plan cancel_subscription confirm_reload reload_preferences process_reloads
            link_customer sync_catalog import_history sync_subscription_group
        }} {throw {TTREK DATA 403} "Operation unavailable in this scope."}
        if {[llength $args]} {throw {TTREK DATA 422} "This operation uses its bound arguments."}
        tailcall {*}$backend
    }
    if {$operation eq "record_event" || $allowed eq "webhook"} {
        if {$allowed ne "webhook" || $operation ne "record_event"} {throw {TTREK DATA 403} "Operation unavailable in this scope."}
        if {[llength $args]} {throw {TTREK DATA 422} "The webhook supplies the verified event."}
        tailcall {*}$backend
    }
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
    if {$operation in {reload_form catalog saved_cards billing_summary checkout_details group_status}} {
        if {$allowed ni {account_read catalog_admin} && ![string is true -strict $allowed]} {
            throw {TTREK DATA 403} "Sign in to read billing."
        }
        switch -- $operation {
            reload_form {
                if {[llength $args]} {throw {TTREK DATA 422} "Expected reload_form without arguments."}
                return [reload_form $prefix [{*}$backend billing_summary] [{*}$backend catalog]]
            }
            catalog - saved_cards {if {[llength $args]} {throw {TTREK DATA 422} "Unexpected billing arguments."}}
            billing_summary {
                if {[llength $args] > 1 || ([llength $args] && [lindex $args 0] ni {full history_only})} {
                    throw {TTREK DATA 422} "Expected full or history_only."
                }
            }
            checkout_details {
                if {[llength $args] != 1 || ![regexp {^checkout_[A-Za-z0-9]{27}$} [lindex $args 0]]} {throw {TTREK DATA 422} "Invalid checkout ID."}
            }
            group_status {
                if {[llength $args] != 1 || ![regexp {^[A-Za-z0-9_-]{1,128}$} [lindex $args 0]]} {throw {TTREK DATA 422} "Expected a subscription group."}
            }
        }
        tailcall {*}$backend $operation {*}$args
    }
    if {$allowed ne "catalog_admin" && ![string is true -strict $allowed]} {return -code error -errorcode {TTREK DATA 403} "Payments require a signed-in same-origin POST on the current preview."}
    switch -- $operation {
        pay_invoice - offer_checkout - setup_checkout - order_checkout {
            switch -- $operation {
                pay_invoice {
                    if {[llength $args] != 1 || ![regexp {^bill_[A-Za-z0-9]{27}$} [lindex $args 0]]} {throw {TTREK DATA 422} "Expected a billing record ID."}
                }
                offer_checkout {
                    if {[llength $args] != 1 || ![regexp {^[A-Za-z0-9_-]{1,128}$} [lindex $args 0]]} {
                        throw {TTREK DATA 422} "Expected a catalog offer key."
                    }
                }
                setup_checkout {
                    if {[llength $args]} {throw {TTREK DATA 422} "Expected setup_checkout without arguments."}
                }
                order_checkout {
                    lassign $args amount currency hold
                    if {[llength $args] == 3 && (![string is integer -strict $hold] || $hold < 1 || $hold > 82800)} {
                        throw {TTREK DATA 422} "Choose a checkout hold of 1 to 82800 seconds."
                    }
                    if {[llength $args] ni {2 3} || ![regexp {^[1-9][0-9]{0,7}$} $amount] || ![regexp {^[a-z]{3}$} $currency]} {
                        throw {TTREK DATA 422} "Expected a positive minor-unit amount and a lowercase currency."
                    }
                }
            }
            set order [{*}$backend $operation {*}$args]
            set id [dict get $order id]
            return [dict create id $id checkout_url $prefix/orders/$id]
        }
        confirm_reload {
            if {[llength $args]} {throw {TTREK DATA 422} "Expected confirm_reload without arguments."}
            tailcall {*}$backend $operation
        }
        open_document {
            if {[llength $args] != 1 || ![regexp {^bill_[A-Za-z0-9]{27}$} [lindex $args 0]]} {throw {TTREK DATA 422} "Expected a billing record ID."}
            tailcall {*}$backend $operation {*}$args
        }
        cancel_subscription {
            lassign $args subscription mode
            if {[llength $args] != 2 || ![regexp {^sub_[a-zA-Z0-9_]{1,250}$} $subscription] || $mode ni {period_end immediate keep}} {
                throw {TTREK DATA 422} "Expected a subscription and cancellation mode."
            }
            tailcall {*}$backend $operation {*}$args
        }
        switch_plan {
            lassign $args subscription offer quote
            if {[llength $args] != 3 || ![regexp {^sub_[a-zA-Z0-9_]{1,250}$} $subscription] ||
                ![regexp {^[A-Za-z0-9_-]{1,128}$} $offer] || ![regexp {^[a-f0-9]{32,128}$} $quote]} {
                throw {TTREK DATA 422} "Expected a subscription, offer and current switch quote."
            }
            {*}$backend $operation {*}$args
            return
        }
        reload_preferences {
            lassign $args enabled minimum pack card consent
            if {$args ne {0} && ([llength $args] != 5 || $enabled ne "1" || ![regexp {^[1-9][0-9]{0,8}$} $minimum] ||
                ![regexp {^[A-Za-z0-9_-]{1,128}~[a-f0-9]{64}$} $pack] || ![regexp {^(bill_[A-Za-z0-9]{27}|pm_[A-Za-z0-9_]{1,250})$} $card] || $consent ne "yes")} {
                throw {TTREK DATA 422} "Choose a credit threshold, quoted pack and saved card, and confirm consent."
            }
            {*}$backend $operation {*}$args
            return
        }
        update_card_expiry {
            if {[llength $args] != 3 || ![valid_card_expiry {*}$args]} {
                throw {TTREK DATA 422} "Enter a valid card expiration month and year."
            }
            tailcall {*}$backend $operation {*}$args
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

package provide ttrek-web-payments::handler 1.7
