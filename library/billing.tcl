# Display Stripe amounts in their charge currency's integer minor units.
proc ::web::payments::money {amount currency} {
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
proc ::web::payments::day {timestamp} {
    if {$timestamp eq "" || $timestamp==0} {return ""}
    clock format $timestamp -gmt 1 -format %Y-%m-%d
}

# Select the display fields for one billing row, omitting Stripe credentials and card data.
proc ::web::payments::summary {resource item} {
    set id [dict get $item id]
    set label $id
    set status [dict getdef $item status ""]
    set detail ""
    set ending 0
    switch -- $resource {
        subscriptions {
            set ending [dict getdef $item cancel_at_period_end 0]
            set end [dict getdef $item cancel_at ""]
            if {$end eq ""} {set end [dict getdef [lindex [dict getdef $item items data {}] 0] current_period_end ""]}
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
    return [dict create id $id label $label status $status detail $detail ending $ending \
        created [day [dict getdef $item created 0]] type [dict getdef $item type ""]]
}

oo::define ::web::payments::Service {
    # Persist only a tenant-bound encrypted projection of a Stripe object.
    method SaveSummary {account resource object {seen {}}} {
        if {$seen eq ""} {set seen [clock seconds]}
        set owner [dict get $account id]
        set summary [::web::payments::summary $resource $object]
        set tag [my Tag $resource [dict get $object id]]
        set context [list billing $owner $resource $tag]
        set params [dict create account $owner resource $resource external $tag id [::web::payments::new_id bill] \
            summary [my Seal $context $summary] created [dict getdef $object created 0] seen $seen]
        my Sql {INSERT INTO wp_billing (id,tenant,account,resource,external_id,summary,created_at,seen_at)
            VALUES (:id,:tenant,:account,:resource,:external,:summary,:created,:seen)
            ON CONFLICT (tenant,resource,external_id) DO UPDATE SET summary=excluded.summary,seen_at=excluded.seen_at
            WHERE wp_billing.account=excluded.account AND wp_billing.seen_at<=excluded.seen_at} $params
        return $summary
    }

    # Read the latest stored rows when Stripe is temporarily unavailable.
    method Cached {account resource} {
        set owner [dict get $account id]
        set params [dict create account $owner resource $resource]
        set rows {}
        foreach r [my Sql {SELECT summary,external_id FROM wp_billing WHERE tenant=:tenant AND account=:account
            AND resource=:resource ORDER BY created_at DESC,id DESC LIMIT 10} $params] {
            lappend rows [my Unseal [list billing $owner $resource [dict get $r external_id]] [dict get $r summary]]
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
            if {$after ne ""} {lappend params starting_after $after}
            try {
                set page [$stripe $resource list -params $params]
            } trap {STRIPE TRANSPORT} {} {return [my Cached $account $resource]} \
              trap {STRIPE HTTP} {msg opts} {
                if {[lindex [dict get $opts -errorcode] 2]>=500} {return [my Cached $account $resource]}
                return -options $opts $msg
            }
            ::tpersist::db_transaction $db {
                foreach item [dict get $page data] {
                    if {[dict getdef $item customer ""] ne $customer} {error "Stripe customer mismatch"}
                    lappend rows [my SaveSummary $account $resource $item]
                }
            }
            if {[dict get $page has_more] && [llength $rows]} {set cursor [dict get [lindex $rows end] id]}
        }
        return [dict create rows $rows next $cursor cached 0]
    }
}
