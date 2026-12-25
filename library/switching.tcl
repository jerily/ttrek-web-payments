oo::define ::ttrek::web::payments::Service {
    # Switching replaces one recurring item. Other subscriptions and externally managed schedules stay under their owner's control.
    method SwitchItem {sub offer} {
        if {[dict get $config subscription_switch_mode] eq "disabled" || [dict get $sub status] ne "active" ||
            [dict getdef $sub cancel_at_period_end 0] || [dict getdef $sub cancel_at {}] ne {} ||
            [dict getdef $sub pause_collection {}] ne {} || [dict getdef $sub pending_update {}] ne {} ||
            [dict getdef $sub items has_more 0] || [llength [dict getdef $sub items data {}]] != 1} {return {}}
        set item [lindex [dict get $sub items data] 0]
        set price [dict get $item price]
        set group [dict getdef $price metadata subscription_group [dict getdef $sub metadata subscription_group {}]]
        foreach entry [dict values $fileOffers] {
            if {[dict get $entry id] eq [dict get $price id]} {set group [dict get $entry subscription_group]; break}
        }
        if {$group eq {} || $group ne [dict get $offer subscription_group] ||
            [dict getdef $price recurring usage_type licensed] ne "licensed" || [dict getdef $item quantity 1] < 1 ||
            [dict get $price id] eq [dict get $offer id] || [dict get $offer interval] eq {} ||
            [dict getdef $price currency {}] ne [dict get $offer currency] ||
            [dict getdef $item id {}] eq {} || [dict getdef $item current_period_end 0] <= [clock seconds]} {return {}}
        return $item
    }

    method SwitchSource {sub item} {
        my Tag switch_source [list [dict get $sub customer] [dict get $sub id] [dict get $item id] \
            [dict get $item price id] [dict getdef $item quantity 1] [dict get $item current_period_end] \
            [dict getdef $sub metadata web_payments_change {}]]
    }

    method SwitchQuote {source offer} {
        my Tag switch_quote [list $source [dict get $config subscription_switch_mode] \
            [dict get $offer key] [dict get $offer name] [::ttrek::web::payments::quote $offer]]
    }

    method AttachedChange {sub} {
        set schedule [dict getdef $sub schedule {}]
        if {$schedule eq {}} {return {}}
        lindex [my Select wp_subscription_switches * {schedule=:schedule} [dict create schedule $schedule]] 0
    }

    # A cancel can follow a lost schedule-create response before the buyer retries the switch.
    method ChangeForCancel {client sub} {
        set schedule [dict getdef $sub schedule {}]
        if {$schedule eq {}} {return {}}
        set change [my AttachedChange $sub]
        if {$change ne {}} {return $change}
        set item [lindex [dict getdef $sub items data {}] 0]
        if {![dict exists $item id] || ![dict exists $item current_period_end]} {return {}}
        set source [my SwitchSource $sub $item]
        set change [lindex [my Select wp_subscription_switches * {source_tag=:source} [dict create source $source]] 0]
        if {$change eq {} || [dict get $change mode] ne "next_renewal" || [dict getdef $change schedule {}] ne {} ||
            [dict get $change created_at] <= [clock seconds]-82800} {return {}}
        set replay [$client subscription_schedules create -params [list from_subscription [dict get $sub id]] \
            -idempotency_key [dict get $change id]]
        if {[dict get $replay id] ne $schedule} {return {}}
        return $change
    }

    # Only a replay of our own from_subscription call may recover an attachment whose response was lost.
    method CanSwitch {sub source quote attached} {
        if {[dict getdef $sub schedule {}] eq {}} {return 1}
        if {$attached ne {}} {
            if {[dict get $attached confirmed]} {
                return [expr {[dict getdef $sub metadata web_payments_change {}] eq [dict get $attached id]}]
            }
            return [expr {[dict get $attached choice] eq $quote}]
        }
        set row [lindex [my Select wp_subscription_switches {choice,created_at} {source_tag=:source} [dict create source $source]] 0]
        expr {[dict getdef $row choice {}] eq $quote && [dict get $row created_at] > [clock seconds]-82800}
    }

    method SwitchOption {sub offer attached} {
        set item [my SwitchItem $sub $offer]
        if {$item eq {}} {return {}}
        set source [my SwitchSource $sub $item]
        set quote [my SwitchQuote $source $offer]
        if {![my CanSwitch $sub $source $quote $attached]} {return {}}
        set total [expr {[dict get $offer amount] * [dict getdef $item quantity 1]}]
        set rate [::ttrek::web::payments::money $total [dict get $offer currency]]
        set count [dict get $offer count]
        set interval [dict get $offer interval]
        append rate " / " [expr {$count == 1 ? $interval : "$count ${interval}s"}]
        ::ttrek::web::payments::strings [dict create key [dict get $offer key] name [dict get $offer name] price $rate quote $quote]
    }

    method ForgetChange {id} {
        set delete [my Scoped [::tpersist::db_delete [my Table wp_subscription_switches]] {id=:id}]
        ::tpersist::db_execute $db $delete -params [dict create id $id]
    }

    method ReleaseSchedule {client schedule change} {
        $client subscription_schedules release $schedule -idempotency_key [my Tag release $schedule]
        my ForgetChange [dict get $change id]
    }

    method switch_plan {uid sid key quote} {
        my Payment switch_plan SwitchPlan $uid $sid $key $quote
    }

    # A host with its own switch UI can bind different timing and billing terms
    # to a distinct quote. Always recompute them from the verified subscription.
    method SwitchTerms {account sub item offer quote} {
        dict create quote $quote mode [dict get $config subscription_switch_mode] fields {proration_behavior always_invoice}
    }

    method SwitchPlan {client uid sid key quote} {
        if {[dict get $config subscription_switch_mode] eq "disabled"} {
            ::ttrek::web::payments::fail 403 "Plan switching is disabled."
        }
        set account [my Account $uid]
        if {[dict getdef $account customer {}] eq {}} {::ttrek::web::payments::fail 404 "Subscription not found."}
        set sub [$client subscriptions retrieve $sid]
        if {[dict get $sub customer] ne [dict get $account customer]} {::ttrek::web::payments::fail 404 "Subscription not found."}
        set offer [my Offer $key]
        if {[dict get $offer subscription_group] eq {}} {
            ::ttrek::web::payments::fail 409 "Choose a recurring price in the current subscription group."
        }
        set state [my GroupState $client $account [dict get $offer subscription_group]]
        if {[dict get $state state] ne "occupied" || [dict get $state subscription id] ne $sid} {
            ::ttrek::web::payments::fail 409 "Review the current subscription before switching plans."
        }
        set sub [dict get $state subscription]
        set item [my SwitchItem $sub $offer]
        if {$item eq {}} {::ttrek::web::payments::fail 409 "This plan change is unavailable. Review Billing."}
        set source [my SwitchSource $sub $item]
        set attached [my AttachedChange $sub]
        set terms [my SwitchTerms $account $sub $item $offer [my SwitchQuote $source $offer]]
        set mode [dict get $terms mode]
        if {$mode ni {next_renewal immediate} || $quote ne [dict get $terms quote] || ![my CanSwitch $sub $source $quote $attached]} {
            ::ttrek::web::payments::fail 409 "The subscription or offer has changed. Review Billing."
        }
        my CheckQuote $client $key [::ttrek::web::payments::quote $offer]
        if {[dict getdef $sub schedule {}] eq {}} {
            # The provider may have released a schedule before the local release response arrived.
            set previous [lindex [my Select wp_subscription_switches {id,schedule} {source_tag=:source AND schedule IS NOT NULL} \
                [dict create source $source]] 0]
            if {$previous ne {}} {
                set remote [$client subscription_schedules retrieve [dict get $previous schedule]]
                if {[dict get $remote status] in {released completed canceled}} {my ForgetChange [dict get $previous id]}
            }
        }
        set end [dict get $item current_period_end]
        set params [dict create id [::ttrek::web::payments::new_id change] source $source choice $quote \
            effective $end label [dict get $offer name] mode $mode now [clock seconds]]
        ::tpersist::db_transaction $db {
            my Insert wp_subscription_switches {id :id source_tag :source choice :choice mode :mode effective :effective label :label created_at :now} \
                $params {tenant source_tag}
            set change [lindex [my Select wp_subscription_switches * {source_tag=:source} [dict create source $source]] 0]
        }
        if {[dict get $change choice] ne $quote || [dict get $change mode] ne $mode} {
            ::ttrek::web::payments::fail 409 "Another plan change is in progress."
        }
        set id [dict get $change id]
        if {$attached ne {} && [dict get $attached confirmed]} {
            my ReleaseSchedule $client [dict get $sub schedule] $attached
            dict unset sub schedule
        }
        if {$mode eq "next_renewal"} {
            my ScheduleSwitch $client $sub $item $offer $change
            return
        }
        set fields [list {items[0][id]} [dict get $item id] {items[0][price]} [dict get $offer id] \
            {items[0][quantity]} [dict getdef $item quantity 1] {metadata[web_payments_change]} $id \
            {billing_cycle_anchor[type]} now {*}[dict get $terms fields] payment_behavior error_if_incomplete]
        try {
            set updated [$client subscriptions update $sid -params $fields -idempotency_key $id]
        } trap {STRIPE HTTP 400} {message options} {
            if {[dict getdef $options -stripe_error type {}] eq "invalid_request_error"} {my ForgetChange $id}
            return -options $options $message
        } trap {STRIPE HTTP 402} {} {
            # Stripe caches failed idempotent requests too. A fresh attempt can use a new payment method.
            my ForgetChange $id
            ::ttrek::web::payments::fail 402 "Payment could not be completed. Your current plan is still active."
        }
        my SaveSummary $client $account subscriptions $updated
    }

    method ScheduleSwitch {client sub item offer change} {
        set id [dict get $change id]
        set attached [dict getdef $sub schedule {}]
        if {[dict getdef $change schedule {}] ne {}} {
            if {$attached ne [dict get $change schedule]} {::ttrek::web::payments::fail 409 "The subscription schedule has changed."}
            set schedule [$client subscription_schedules retrieve $attached]
        } else {
            try {
                set schedule [$client subscription_schedules create -params [list from_subscription [dict get $sub id]] -idempotency_key $id]
            } trap {STRIPE HTTP 400} {message options} {
                if {[dict getdef $options -stripe_error type {}] eq "invalid_request_error"} {my ForgetChange $id}
                return -options $options $message
            }
            if {$attached ne {} && $attached ne [dict get $schedule id]} {::ttrek::web::payments::fail 409 "The subscription has another schedule."}
            my Update wp_subscription_switches {schedule :schedule} {id=:id} [dict create id $id schedule [dict get $schedule id]]
        }
        set sid [dict get $schedule id]
        if {[dict get $schedule subscription] ne [dict get $sub id] || [dict get $schedule status] ne "active"} {
            ::ttrek::web::payments::fail 409 "The subscription schedule is no longer active."
        }
        if {[dict getdef $schedule metadata web_payments_change {}] ne $id} {
            set phase [lindex [dict get $schedule phases] 0]
            if {[llength [dict get $schedule phases]] != 1 || [llength [dict get $phase items]] != 1 ||
                [dict get [lindex [dict get $phase items] 0] price] ne [dict get $item price id]} {
                ::ttrek::web::payments::fail 409 "The subscription schedule has changed."
            }
            if {[dict getdef $phase add_invoice_items {}] ne {} || [dict getdef $phase trial_end 0] > [clock seconds]} {
                my ReleaseSchedule $client $sid $change
                ::ttrek::web::payments::fail 409 "Contact support to change this custom billing schedule."
            }
            set end [dict get $item current_period_end]
            set fields [list end_behavior release proration_behavior none {metadata[web_payments_change]} $id \
                {phases[0][start_date]} [dict get $phase start_date] {phases[0][end_date]} $end \
                {phases[1][start_date]} $end {phases[1][metadata][web_payments_change]} $id]
            foreach index {0 1} {
                set price [expr {$index ? [dict get $offer id] : [dict get $item price id]}]
                lappend fields {*}[::ttrek::web::payments::switch_phase $index $phase $price [dict getdef $item quantity 1]]
            }
            set interval [dict get $offer interval]
            if {$interval eq "day"} {
                lappend fields {phases[1][end_date]} [expr {$end+86400*[dict get $offer count]}]
            } else {
                lappend fields {phases[1][duration][interval]} $interval {phases[1][duration][interval_count]} [dict get $offer count]
            }
            try {
                $client subscription_schedules update $sid -params $fields -idempotency_key ${id}_phases
            } trap {STRIPE HTTP 400} {message options} {
                if {[dict getdef $options -stripe_error type {}] eq "invalid_request_error"} {my ReleaseSchedule $client $sid $change}
                return -options $options $message
            }
        }
        my Update wp_subscription_switches {confirmed 1} {id=:id} [dict create id $id]
    }
}

# Preserve the inherited phase's billing settings when replacing the price for its next interval.
proc ::ttrek::web::payments::switch_phase {index phase price quantity} {
    set prefix [format {phases[%d]} $index]
    set item [lindex [dict get $phase items] 0]
    set itemPath [format {%s[items][0]} $prefix]
    set fields [list [format {%s[proration_behavior]} $prefix] none [format {%s[price]} $itemPath] $price \
        [format {%s[quantity]} $itemPath] $quantity]
    foreach key {currency collection_method default_payment_method description application_fee_percent on_behalf_of billing_cycle_anchor} {
        if {[dict getdef $phase $key {}] ne {}} {lappend fields [format {%s[%s]} $prefix $key] [dict get $phase $key]}
    }
    foreach path {
        {automatic_tax enabled} {automatic_tax liability type} {automatic_tax liability account}
        {invoice_settings days_until_due} {invoice_settings issuer type} {invoice_settings issuer account}
        {billing_thresholds amount_gte} {billing_thresholds reset_billing_cycle_anchor}
        {transfer_data destination} {transfer_data amount_percent}
    } {
        set value [dict getdef $phase {*}$path {}]
        if {$value eq {}} continue
        if {[lindex $path end] in {enabled reset_billing_cycle_anchor}} {set value [expr {$value ? "true" : "false"}]}
        lappend fields [format {%s[%s]} $prefix [join $path {][}]] $value
    }
    foreach taxId [dict getdef $phase invoice_settings account_tax_ids {}] {
        lappend fields [format {%s[invoice_settings][account_tax_ids][]} $prefix] $taxId
    }
    if {[dict getdef $item billing_thresholds usage_gte {}] ne {}} {
        lappend fields [format {%s[billing_thresholds][usage_gte]} $itemPath] [dict get $item billing_thresholds usage_gte]
    }
    foreach {object path} [list $phase $prefix $item $itemPath] {
        dict for {key value} [dict getdef $object metadata {}] {
            if {$index == 1 && $path eq $prefix && $key eq "web_payments_change"} continue
            lappend fields [format {%s[metadata][%s]} $path $key] $value
        }
        set n 0
        foreach discount [dict getdef $object discounts {}] {
            foreach key {discount promotion_code coupon} {
                if {[dict getdef $discount $key {}] eq {}} continue
                lappend fields [format {%s[discounts][%d][%s]} $path $n $key] [dict get $discount $key]
                break
            }
            incr n
        }
    }
    foreach rate [dict getdef $phase default_tax_rates {}] {lappend fields [format {%s[default_tax_rates][]} $prefix] $rate}
    foreach rate [dict getdef $item tax_rates {}] {lappend fields [format {%s[items][0][tax_rates][]} $prefix] $rate}
    return $fields
}
