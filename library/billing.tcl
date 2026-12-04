# Display Stripe amounts in their charge currency's integer minor units.
proc ::ttrek::web::payments::money {amount currency} {
    set digits 2
    if {$currency in {bif clp djf gnf jpy kmf krw mga pyg rwf ugx vnd vuv xaf xof xpf}} {set digits 0}
    if {$currency in {isk ugx}} {set digits 2}
    if {$currency in {bhd jod kwd omr tnd}} {set digits 3}
    set value $amount
    if {$digits} {
        set scale [expr {10 ** $digits}]
        set value [format "%s%d.%0*d" [expr {$amount<0 ? "-" : ""}] [expr {abs($amount)/$scale}] \
            $digits [expr {abs($amount)%$scale}]]
    }
    return "[string toupper $currency] $value"
}

# Format a billing date in UTC without depending on the host timezone.
proc ::ttrek::web::payments::day {timestamp} {
    if {$timestamp eq "" || $timestamp==0} {return ""}
    clock format $timestamp -gmt 1 -format %Y-%m-%d
}

# Format only the displayable portion of a method used for this transaction.
proc ::ttrek::web::payments::method_label {method} {
    set type [dict getdef $method type {}]
    if {$type eq "card"} {
        set brand [string totitle [dict getdef $method card brand Card]]
        set last4 [dict getdef $method card last4 {}]
        if {[regexp {^[0-9]{4}$} $last4]} {return "$brand •••• $last4"}
        return $brand
    }
    if {$type ne {}} {return [string totitle [string map {_ " "} $type]]}
    return "Payment method unavailable"
}

proc ::ttrek::web::payments::subscription_end {item} {
    set end [dict getdef $item cancel_at {}]
    if {$end eq {}} {set end [dict getdef [lindex [dict getdef $item items data {}] 0] current_period_end {}]}
    return $end
}

proc ::ttrek::web::payments::subscription_label {items} {
    set labels {}
    foreach item $items {
        set price [dict getdef $item price [dict getdef $item plan {}]]
        set name [dict getdef $price nickname {}]
        set product [dict getdef $price product {}]
        if {$name eq {} && [dict exists $product name]} {set name [dict get $product name]}
        if {$name eq {}} {set name Subscription}
        set interval [dict getdef $price recurring interval [dict getdef $price interval {}]]
        set amount [dict getdef $price unit_amount [dict getdef $price amount {}]]
        if {$amount ne {} && [dict exists $price currency]} {append name " · [money $amount [dict get $price currency]]"}
        if {$interval ne {}} {
            set count [dict getdef $price recurring interval_count [dict getdef $price interval_count 1]]
            append name / [expr {$count == 1 ? $interval : "$count ${interval}s"}]
        }
        lappend labels $name
    }
    if {![llength $labels]} {return Subscription}
    return [join $labels {, }]
}

# Only live Stripe responses supply document links. These fields stay outside the saved summary.
proc ::ttrek::web::payments::document_url {resource item} {
    switch -- $resource {
        invoices {set url [dict getdef $item hosted_invoice_url {}]}
        charges {set url [dict getdef $item receipt_url {}]}
        payment_intents {
            set charge [dict getdef $item latest_charge {}]
            if {[dict getdef $charge customer {}] ne [dict get $item customer]} {return {}}
            set url [dict getdef $charge receipt_url {}]
        }
        default {return {}}
    }
    if {[regexp {^https://[a-zA-Z0-9.-]+/[^[:space:][:cntrl:]\\]+$} $url]} {return $url}
    return {}
}

# Select the display fields for one billing row, omitting Stripe credentials and card data.
proc ::ttrek::web::payments::summary {resource item} {
    set id [dict get $item id]
    set label $id
    set status [dict getdef $item status ""]
    set detail ""
    set ending 0
    switch -- $resource {
        subscriptions {
            set ending [dict getdef $item cancel_at_period_end 0]
            set label [subscription_label [dict getdef $item items data {}]]
            set end [subscription_end $item]
            if {$end ne ""} {
                set detail "[expr {$ending ? "Scheduled end" : "Period ends"}] [day $end]"
            } elseif {$ending} {set detail "Scheduled to end at period end"}
            if {$status eq "canceled"} {set detail "Ended [day [dict getdef $item ended_at {}]]"}
        }
        invoices {
            set label [dict getdef $item number $id]
            set detail [money [dict get $item total] [dict get $item currency]]
        }
        charges - payment_intents {
            set method [dict getdef $item payment_method_details {}]
            if {$resource eq "payment_intents"} {
                set charge [dict getdef $item latest_charge {}]
                if {[dict exists $charge payment_method_details]} {set method [dict get $charge payment_method_details]}
                if {$method eq {}} {
                    set selected [dict getdef $item payment_method {}]
                    if {[dict exists $selected type]} {set method $selected}
                }
            }
            set label [method_label $method]
            set detail [money [dict get $item amount] [dict get $item currency]]
            if {[dict getdef $item amount_refunded 0]>0} {
                append detail " (refunded [money [dict get $item amount_refunded] [dict get $item currency]])"
            }
        }
        payment_methods {
            set type [dict get $item type]
            set label [string totitle $type]
            if {$type eq "card"} {
                set label "[string totitle [dict get $item card brand]] •••• [dict get $item card last4]"
                set detail [format {Expires %02d/%d} [dict get $item card exp_month] [dict get $item card exp_year]]
            }
        }
    }
    set row [dict create id $id label $label status $status detail $detail ending $ending \
        created [day [dict getdef $item created 0]] type [dict getdef $item type ""]]
    if {$resource eq "subscriptions"} {dict set row end_at $end}
    if {$resource eq "payment_methods"} {
        dict set row allow_redisplay [dict getdef $item allow_redisplay unspecified]
    }
    return $row
}

oo::define ::ttrek::web::payments::Service {
    # The unique subject and generated primary key allocate once across concurrent reads and events.
    method SupportLabel {subject} {
        set params [dict create subject $subject]
        set row [lindex [my Select wp_support_ids id {subject=:subject} $params] 0]
        if {$row eq {}} {
            my Insert wp_support_ids {subject :subject} $params {tenant subject}
            set row [lindex [my Select wp_support_ids id {subject=:subject} $params] 0]
        }
        set number [expr {99999999 + [dict get $row id]}]
        if {$number > 999999999} {error "Billing support number range exhausted"}
        return [format {#%s-%s-%s} [string range $number 0 2] [string range $number 3 5] [string range $number 6 8]]
    }

    # Trusted support tooling can resolve a displayed number inside this tenant and Stripe mode.
    method support_lookup {label} {
        if {![regexp {^#?([1-9][0-9]{2})-?([0-9]{3})-?([0-9]{3})$} $label -> first middle last]} {return {}}
        set number "$first$middle$last"
        set id [expr {$number - 99999999}]
        set mapping [lindex [my Select wp_support_ids subject {id=:id} [dict create id $id]] 0]
        if {$mapping eq {}} {return {}}
        set subject [dict get $mapping subject]
        if {![string match pacct_* $subject]} {return {}}
        return [dict create resource account account $subject]
    }

    # Fetch product names for prices without nicknames. List expansions have a depth limit.
    method SubscriptionItems {object} {
        set page [dict getdef $object items {}]
        set items {}
        while {1} {
            foreach item [dict getdef $page data {}] {
                set field [expr {[dict exists $item price] ? "price" : "plan"}]
                set price [dict get $item $field]
                set product [dict getdef $price product {}]
                if {[dict getdef $price nickname {}] eq {} && $product ne {} && ![dict exists $product id]} {
                    try {
                        dict set item $field product [$stripe products retrieve $product]
                    } trap {STRIPE HTTP 404} {} {
                        # A removed product can still occur in subscription history.
                        dict set item $field product {}
                    }
                }
                lappend items $item
            }
            if {![dict getdef $page has_more 0]} {return $items}
            set page [$stripe subscription_items list -params [list subscription [dict get $object id] \
                limit 100 starting_after [dict get [lindex $items end] id] {expand[]} data.price.product]]
        }
    }

    # Persist only a tenant-bound encrypted projection of a Stripe object.
    method SaveSummary {account resource object {seen {}}} {
        if {$seen eq ""} {set seen [clock seconds]}
        set owner [dict get $account id]
        if {$resource eq "subscriptions"} {
            dict set object items data [my SubscriptionItems $object]
        }
        if {$resource eq "payment_intents"} {
            set charge [dict getdef $object latest_charge {}]
            if {$charge ne {} && ![dict exists $charge id]} {
                set charge [$stripe charges retrieve $charge]
                if {[dict get $charge customer] ne [dict get $object customer]} {error "Stripe customer mismatch"}
                dict set object latest_charge $charge
            }
            set method [dict getdef $object payment_method {}]
            if {$charge eq {} && $method ne {} && ![dict exists $method id]} {
                try {
                    set selected [$stripe payment_methods retrieve $method]
                    set methodCustomer [dict getdef $selected customer {}]
                    if {[dict get $selected id] ne $method || ($methodCustomer ne {} && $methodCustomer ne [dict get $object customer])} {
                        error "Stripe payment method mismatch"
                    }
                    dict set object payment_method $selected
                } trap {STRIPE HTTP 404} {} {
                    dict unset object payment_method
                }
            }
        }
        set summary [::ttrek::web::payments::summary $resource $object]
        set tag [my Tag $resource [dict get $object id]]
        set context [list billing $owner $resource $tag]
        set params [dict create account $owner resource $resource external $tag id [::ttrek::web::payments::new_id bill] \
            summary [my Seal $context $summary] created [dict getdef $object created 0] seen $seen]
        ::tpersist::db_transaction $db {
            set saved [my Insert wp_billing {id :id account :account resource :resource external_id :external
                summary :summary created_at :created seen_at :seen} $params {tenant resource external_id}]
            if {!$saved} {
                my Update wp_billing {summary :summary seen_at :seen} \
                    {resource=:resource AND external_id=:external AND account=:account AND seen_at<=:seen} \
                    [dict filter $params key summary seen resource external account]
            }
        }
        if {[dict get $config show_stripe_document_links]} {
            set url [::ttrek::web::payments::document_url $resource $object]
            if {$url ne {}} {dict set summary document_url $url}
        }
        return $summary
    }

    # Read eligible cards from this buyer's encrypted billing records.
    method CheckoutCards {account {billingId {}}} {
        set owner [dict get $account id]
        set filter {account=:account AND resource='payment_methods'}
        set params [dict create account $owner]
        if {$billingId ne ""} {
            append filter { AND id=:id}
            dict set params id $billingId
        }
        set cards {}
        foreach row [my Select wp_billing {id,summary,external_id} $filter $params {created_at DESC,id DESC}] {
            set context [list billing $owner payment_methods [dict get $row external_id]]
            set card [my Unseal $context [dict get $row summary]]
            if {[dict get $card type] eq "card" && [dict getdef $card allow_redisplay ""] eq "always"} {
                dict set cards [dict get $row id] $card
            }
        }
        return $cards
    }

    # Read the latest stored rows when Stripe is temporarily unavailable.
    method Cached {account resource} {
        set owner [dict get $account id]
        set params [dict create account $owner resource $resource]
        set rows {}
        foreach r [my Select wp_billing {summary,external_id} {account=:account AND resource=:resource} \
            $params {created_at DESC,id DESC} 10] {
            set summary [my Unseal [list billing $owner $resource [dict get $r external_id]] [dict get $r summary]]
            lappend rows [dict remove $summary support]
        }
        return [dict create rows $rows next "" cached 1]
    }

    # Read a customer-scoped Stripe page and persist its billing summaries through tpersist.
    method history {uid resource {after {}}} {
        if {$resource ni {subscriptions invoices charges payment_intents payment_methods}} {error "unknown billing resource"}
        set account [my Account $uid]
        set customer [dict getdef $account customer ""]
        set rows {}
        set cursor ""
        if {$customer ne ""} {
            set params [list customer $customer limit 10]
            if {$resource eq "subscriptions"} {lappend params status all}
            if {$resource eq "payment_intents"} {lappend params {expand[]} data.latest_charge {expand[]} data.payment_method}
            if {$after ne ""} {lappend params starting_after $after}
            try {
                set page [$stripe $resource list -params $params]
                ::tpersist::db_transaction $db {
                    foreach item [dict get $page data] {
                        if {[dict getdef $item customer ""] ne $customer} {error "Stripe customer mismatch"}
                        lappend rows [my SaveSummary $account $resource $item]
                    }
                }
            } trap {STRIPE TRANSPORT} {} {return [my Cached $account $resource]} \
              trap {STRIPE HTTP} {msg opts} {
                if {[lindex [dict get $opts -errorcode] 2]>=500} {return [my Cached $account $resource]}
                return -options $opts $msg
            }
            if {[dict get $page has_more] && [llength $rows]} {set cursor [dict get [lindex $rows end] id]}
        }
        return [dict create rows $rows next $cursor cached 0]
    }
}
