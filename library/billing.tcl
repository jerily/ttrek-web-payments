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
        if {[dict get $item type] eq "card"} {set row [dict merge $row [dict filter [dict get $item card] key brand last4 exp_month exp_year]]}
        dict set row allow_redisplay [dict getdef $item allow_redisplay unspecified]
    }
    return $row
}

oo::define ::ttrek::web::payments::Service {
    # Resolve the reference only in this tenant and Stripe mode.
    method support_lookup {reference} {
        if {[string match "#*" $reference]} {set reference [string range $reference 1 end]}
        set row [lindex [my Select wp_accounts id {support_id=:ref} [dict create ref $reference]] 0]
        if {$row eq {}} {return {}}
        return [dict create resource account account [dict get $row id]]
    }

    # Fetch product names for prices without nicknames. List expansions have a depth limit.
    method SubscriptionItems {client object} {
        set page [dict getdef $object items {}]
        set items {}
        while {1} {
            foreach item [dict getdef $page data {}] {
                set field [expr {[dict exists $item price] ? "price" : "plan"}]
                set price [dict get $item $field]
                set product [dict getdef $price product {}]
                if {[dict getdef $price nickname {}] eq {} && $product ne {} && ![dict exists $product id]} {
                    try {
                        dict set item $field product [$client products retrieve $product]
                    } trap {STRIPE HTTP 404} {} {
                        # A removed product can still occur in subscription history.
                        dict set item $field product {}
                    }
                }
                lappend items $item
            }
            if {![dict getdef $page has_more 0]} {return $items}
            set page [$client subscription_items list -params [list subscription [dict get $object id] \
                limit 100 starting_after [dict get [lindex $items end] id] {expand[]} data.price.product]]
        }
    }

    # Resolve invoice-backed payments, including subscriptions managed outside this service.
    method Document {client resource object} {
        set mode [dict get $config stripe_document_link_mode]
        if {$mode eq "off" || $resource ni {invoices payment_intents charges}} {return {}}
        set customer [dict get $object customer]
        set invoice {}
        if {$resource eq "invoices"} {
            set invoice $object
        } else {
            if {$resource eq "payment_intents"} {
                set pi [dict get $object id]
                set charge [dict getdef $object latest_charge {}]
            } else {
                set pi [dict getdef $object payment_intent {}]
                set charge $object
            }
            if {$mode eq "receipt"} {
                set url [dict getdef $charge receipt_url {}]
                set target charges
                set id [dict getdef $charge id {}]
                set label view_receipt
            } else {
                if {$pi eq {} || [dict get $object status] ne "succeeded"} {return {}}
                set params [list {payment[type]} payment_intent {payment[payment_intent]} $pi status paid \
                    {expand[]} data.invoice limit 1]
                set page [$client invoice_payments list -params $params]
                set payment [lindex [dict get $page data] 0]
                if {[dict getdef $payment payment payment_intent {}] ne $pi} {return {}}
                set invoice [dict get $payment invoice]
                if {![dict exists $invoice id]} {set invoice [$client invoices retrieve $invoice]}
                if {[dict getdef $invoice customer {}] ne $customer} {return {}}
            }
        }
        if {$invoice ne {}} {
            if {[dict get $invoice status] ne "paid"} {
                return {}
            }
            set url [dict getdef $invoice hosted_invoice_url {}]
            set target invoices
            set id [dict get $invoice id]
            set label view_invoice
            if {$mode eq "hosted_invoice" && [dict get $invoice status] eq "paid"} {set label view_invoice_and_receipt}
        }
        if {![regexp {^https://[a-zA-Z0-9.-]+/[^[:space:][:cntrl:]\\]+$} $url]} {return {}}
        return [dict create document_url $url document_label $label resource $target id $id]
    }

    method open_document {uid record} {my OpenDocument [my Account $uid] $record}

    # Resolve a previously seen document only after its owner clicks View.
    method OpenDocument {account record} {
        set owner [dict get $account id]
        set row [lindex [my Select wp_billing {summary,resource,external_id} {account=:account AND id=:id} \
            [dict create account $owner id $record]] 0]
        if {$row ne {}} {
            set summary [my Unseal [list billing $owner [dict get $row resource] [dict get $row external_id]] [dict get $row summary]]
            set mode [dict get $config stripe_document_link_mode]
            if {$mode ne "off" && [dict getdef $summary document mode {}] eq $mode} {
                set document [dict get $summary document]
                return [my Payment open_document RetrieveDocument $account $document]
            }
        }
        ::ttrek::web::payments::fail 404 "Document unavailable."
    }

    method RetrieveDocument {client account document} {
        set resource [dict get $document resource]
        set object [$client $resource retrieve [dict get $document id]]
        if {[dict get $object customer] eq [dict get $account customer]} {
            set url [dict getdef [my Document $client $resource $object] document_url {}]
            if {$url ne {}} {return $url}
        }
        ::ttrek::web::payments::fail 404 "Document unavailable."
    }

    # Stripe scopes refunds to the charge. Follow all pages, including partial and pending refunds.
    method ChargeRefunds {client charge} {
        set id [dict get $charge id]
        set page [dict getdef $charge refunds {}]
        if {$page eq {}} {
            set page [$client refunds list -params [list charge $id limit 100]]
        }
        set rows {}
        while {1} {
            foreach refund [dict get $page data] {
                if {[dict get $refund charge] ne $id} {error "Stripe refund charge mismatch"}
                lappend rows [dict create id [dict get $refund id] status [dict get $refund status] \
                    detail [::ttrek::web::payments::money [dict get $refund amount] [dict get $refund currency]] \
                    created [::ttrek::web::payments::day [dict get $refund created]]]
            }
            if {![dict get $page has_more]} {return $rows}
            set page [$client refunds list -params [list charge $id limit 100 starting_after [dict get [lindex $rows end] id]]]
        }
    }

    # Persist only a tenant-bound encrypted projection of a Stripe object.
    method SaveSummary {client account resource object {seen {}} {documents false}} {
        lassign [my PrepareSummary $client $resource $object $documents] summary document
        my StoreSummary $account $resource $object $summary $seen
        set summary [dict remove $summary document hosted_invoice_url]
        if {$documents && $resource eq "payment_methods"} {
            set record [lindex [my Select wp_billing id {account=:account AND resource=:resource AND external_id=:tag AND removed=0} \
                [dict create account [dict get $account id] resource $resource tag [my Tag $resource [dict get $object id]]]] 0]
            dict set summary saved_card [dict getdef $record id {}]
        }
        if {$documents} {return [dict merge $summary [dict filter $document key document_url document_label]]}
        return $summary
    }

    method PayableInvoice {invoice} {
        expr {[dict getdef $invoice status {}] eq "open" && [dict getdef $invoice amount_remaining 0] > 0 &&
            [dict getdef $invoice collection_method {}] eq "charge_automatically" && [dict getdef $invoice attempt_count 0] > 0 &&
            [dict getdef $invoice billing_reason {}] in {subscription_cycle subscription_threshold automatic_pending_invoice_item_invoice}}
    }

    method PrepareSummary {client resource object {documents false}} {
        if {$resource eq "subscriptions"} {
            dict set object items data [my SubscriptionItems $client $object]
        }
        if {$resource eq "payment_intents"} {
            set charge [dict getdef $object latest_charge {}]
            if {$charge ne {} && ![dict exists $charge id]} {
                set charge [$client charges retrieve $charge -params {{expand[]} refunds}]
                if {[dict get $charge customer] ne [dict get $object customer]} {error "Stripe customer mismatch"}
                dict set object latest_charge $charge
            }
            if {$charge ne {} && [dict getdef $charge customer {}] ne [dict get $object customer]} {
                set charge {}
                dict unset object latest_charge
            }
            set method [dict getdef $object payment_method {}]
            if {$charge eq {} && $method ne {} && ![dict exists $method id]} {
                try {
                    set selected [$client payment_methods retrieve $method]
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
        if {$resource eq "charges"} {set charge $object}
        if {$resource in {charges payment_intents} && $charge ne {}} {
            dict set summary refunds [my ChargeRefunds $client $charge]
        }
        set document {}
        set mode [dict get $config stripe_document_link_mode]
        if {$documents || $resource eq "invoices" || $mode eq "receipt"} {
            set document [my Document $client $resource $object]
            if {$document ne {}} {
                dict set summary document [dict merge [dict remove $document document_url] [list mode $mode]]
            }
        }
        if {$resource eq "invoices"} {
            dict set summary amount_remaining [dict getdef $object amount_remaining 0]
            dict set summary currency [dict get $object currency]
            set url [dict getdef $object hosted_invoice_url {}]
            if {[regexp {^https://[^/[:space:]\\]+/[^[:space:][:cntrl:]\\]+$} $url]} {
                dict set summary hosted_invoice_url $url
            }
        }
        return [list $summary $document]
    }

    method StoreSummary {account resource object summary seen {removed 0}} {
        if {$seen eq ""} {set seen [clock seconds]}
        set owner [dict get $account id]
        set tag [my Tag $resource [dict get $object id]]
        set context [list billing $owner $resource $tag]
        set transaction [expr {$resource eq "payment_intents" || ($resource eq "charges" && [dict getdef $object payment_intent {}] eq {})}]
        set params [dict create account $owner resource $resource transaction $transaction removed $removed external $tag id [::ttrek::web::payments::new_id bill] \
            summary [my Seal $context $summary] created [dict getdef $object created 0] seen $seen]
        ::tpersist::db_transaction $db {
            set saved [my Insert wp_billing {id :id account :account resource :resource external_id :external
                summary :summary created_at :created seen_at :seen is_transaction :transaction removed :removed} $params {tenant resource external_id}]
            if {!$saved} {
                if {$resource eq "invoices" && [dict get $summary status] ne "paid"} {
                    set current [lindex [my Select wp_billing summary {resource=:resource AND external_id=:external AND account=:account} \
                        [dict filter $params key resource external account]] 0]
                    if {$current ne {} && [dict get [my Unseal $context [dict get $current summary]] status] eq "paid"} {return}
                }
                my Update wp_billing {summary :summary seen_at :seen is_transaction :transaction removed :removed} \
                    {resource=:resource AND external_id=:external AND account=:account AND (seen_at<:seen OR (seen_at=:seen AND removed<=:removed))} \
                    [dict filter $params key summary seen resource external account transaction removed]
            }
        }
    }

    method BillingResources {} {
        if {[dict get $config billing_history_layout] eq "invoices_only"} {return {invoices payment_failures}}
        set resources {subscriptions invoices payment_failures}
        if {[dict get $config billing_history_layout] eq "separate"} {lappend resources payment_intents charges}
        return [linsert $resources end payment_methods]
    }

    method UpdateGroups {account catalog} {
        set groups {}
        set switches {}
        set scheduled {}
        foreach offer [dict values $catalog] {
            set group [dict get $offer subscription_group]
            if {$group eq {}} {continue}
            if {![dict exists $groups $group]} {
                set state [my BillingGroup $account $group]
                if {[dict get $state state] eq "occupied"} {
                    set sub [dict get $state subscription]
                    set change [my AttachedChange $sub]
                    dict set state attached $change
                    if {[dict getdef $change confirmed 0] && [dict getdef $sub metadata web_payments_change {}] ne [dict get $change id]} {
                        dict set scheduled [dict get $sub id] "[dict get $change label] on [::ttrek::web::payments::day [dict get $change effective]] UTC"
                    }
                }
                dict set groups $group $state
            }
            set state [dict get $groups $group]
            if {[dict get $state state] eq "occupied"} {
                set sub [dict get $state subscription]
                set option [my SwitchOption $sub $offer [dict get $state attached]]
                if {$option ne {}} {dict lappend switches [dict get $sub id] $option}
            }
        }
        set displayGroups {}
        dict for {key state} $groups {dict set displayGroups $key [dict filter $state key state checkout_url]}
        set id [dict get $account id]
        set snapshot [dict create groups $displayGroups switches $switches scheduled $scheduled switch_mode [dict get $config subscription_switch_mode]]
        my Update wp_accounts {group_summary :summary} {id=:id} [dict create id $id summary [my Seal [list groups $id] $snapshot]]
    }

    method billing_summary {uid {scope full}} {my BillingSummary $uid $scope {}}

    method BillingSummary {uid scope pages} {
        set account [my Account $uid]
        if {$pages eq {}} {
            foreach resource [my BillingResources] {dict set pages $resource [my Cached $account $resource]}
        }
        set summary [dict create support_id [dict get $account support_id] sections $pages]
        if {$scope eq "history_only"} {return $summary}
        set snapshot [dict merge {groups {} scheduled {} switches {}} [my StoredGroups $account]]
        set switches {}
        if {[dict getdef $snapshot switch_mode {}] eq [dict get $config subscription_switch_mode]} {
            dict for {id options} [dict get $snapshot switches] {
                dict set switches $id [lmap option $options {::tjson::typed_to_simple $option}]
            }
        }
        dict set snapshot switches $switches
        set pending [lindex [my Select wp_orders status {id=:id AND account=:account} \
            [dict create id [dict get $account reload_id] account [dict get $account id]]] 0]
        set agreement {}
        if {[dict get $account enabled]} {
            set row [lindex [my Select wp_consents quote {id=:id AND account=:account} \
                [dict create id [dict get $account consent] account [dict get $account id]]] 0]
            set agreement [dict filter [dict get $row quote] key amount credits currency]
        }
        return [dict merge $summary $snapshot [dict filter $account key balance enabled minimum notice] \
            [dict create agreement $agreement cancellation_modes [dict get $config cancellation_modes] \
            automatic [dict get $config auto_reload_enabled] switch_mode [dict get $config subscription_switch_mode] \
            recover [expr {[dict getdef $pending status {}] eq "action_required"}] reload_id [dict get $account reload_id] publishable_key [dict get $config stripe_publishable_key]]]
    }

    method update_card_expiry {uid billingId month year} {
        my Payment update_card_expiry UpdateCardExpiry $uid $billingId $month $year
    }

    method UpdateCardExpiry {client uid billingId month year} {
        if {![::ttrek::web::payments::valid_card_expiry $billingId $month $year]} {
            ::ttrek::web::payments::fail 422 "Enter a valid card expiration month and year."
        }
        set account [my Account $uid]
        set method [my VerifiedCard $client $account $billingId]
        set card [$client payment_methods update $method -params [list {card[exp_month]} [scan $month %d] {card[exp_year]} $year]]
        if {[dict get $card id] ne $method || [dict getdef $card customer {}] ne [dict get $account customer]} {
            error "Stripe payment method mismatch"
        }
        my SaveSummary $client $account payment_methods $card
        return
    }

    method saved_cards {uid {kind {}}} {
        set result {}
        dict for {id card} [my CheckoutCards [my Account $uid] {} $kind] {
            lappend result [dict merge [dict filter $card key label detail brand last4 exp_month exp_year] [list id $id]]
        }
        return $result
    }

    method stored_offers {uid} {
        set offers [my StoredCatalog]
        dict for {key offer} $offers {
            dict set offers $key checkout_url $prefix/checkout/$key
            if {[dict get $offer credits] > 0} {
                set terms [::ttrek::web::payments::quote $offer]
                dict set offers $key reload_pack "$key~[::ttrek::web::payments::quote_tag $terms]"
            }
        }
        return $offers
    }

    method checkout_details {uid checkout} {
        set flow [my reserved_order $uid $checkout]
        dict set flow terms [dict filter [dict get $flow terms] key amount currency interval count credits setup_future_usage usage]
        dict set flow publishable_key [dict get $config stripe_publishable_key]
        return $flow
    }

    # Apply the same redisplay policy to the local picker and the fresh Stripe result.
    method CardEligible {kind card} {
        expr {[dict get $card type] eq "card" && [dict getdef $card allow_redisplay {}] eq "always"}
    }

    # Read eligible cards from this buyer's encrypted billing records.
    method CheckoutCards {account {billingId {}} {kind {}}} {
        set owner [dict get $account id]
        set filter {account=:account AND removed=0 AND resource='payment_methods'}
        set params [dict create account $owner]
        if {$billingId ne ""} {
            append filter { AND id=:id}
            dict set params id $billingId
        }
        set cards {}
        foreach row [my Select wp_billing {id,summary,external_id} $filter $params {created_at DESC,id DESC}] {
            set context [list billing $owner payment_methods [dict get $row external_id]]
            set card [my Unseal $context [dict get $row summary]]
            if {[my CardEligible $kind $card]} {
                dict set cards [dict get $row id] $card
            }
        }
        return $cards
    }

    # Read the latest stored rows when Stripe is temporarily unavailable.
    method Cached {account resource} {my CachedPage $account $resource {}}

    method CachedPage {account resource after} {
        set owner [dict get $account id]
        set filter {account=:account AND removed=0}
        set params [dict create account $owner]
        if {$resource eq "transactions"} {
            append filter { AND is_transaction=1}
        } else {
            append filter { AND resource=:resource}
            dict set params resource $resource
        }
        if {$after ne {}} {
            set point [lindex [my Select wp_billing created_at "$filter AND id=:id" [dict merge $params [list id $after]]] 0]
            if {$point eq {}} {::ttrek::web::payments::fail 404 "Billing page unavailable."}
            append filter { AND (created_at<:at OR (created_at=:at AND id<:id))}
            dict set params at [dict get $point created_at]
            dict set params id $after
        }
        set items [my Select wp_billing {id,summary,external_id,resource} $filter $params {created_at DESC,id DESC} 11]
        set next {}
        if {[llength $items] > 10} {set next [dict get [lindex $items 9] id]}
        set rows {}
        foreach r [lrange $items 0 9] {
            set context [list billing $owner [dict get $r resource] [dict get $r external_id]]
            set row [my Unseal $context [dict get $r summary]]
            if {[dict getdef $row document mode {}] eq [dict get $config stripe_document_link_mode]} {
                dict set row document_record [dict get $r id]
                dict set row document_label [dict get $row document document_label]
            }
            if {$resource eq "payment_methods"} {dict set row saved_card [dict get $r id]}
            if {$resource eq "invoices" && [dict get $row status] eq "open" && [dict getdef $row amount_remaining 0] > 0 &&
                [my InvoiceMarker $account failed_invoices [dict get $row id]] ne {}} {
                dict set row payable_record [dict get $r id]
            }
            set row [dict remove $row document hosted_invoice_url payment_url]
            lappend rows $row
        }
        return [dict create rows $rows next $next cached 1]
    }

    method StripePage {client customer resource after} {
        set params [list customer $customer limit 10]
        switch -- $resource {
            subscriptions {lappend params status all}
            charges {lappend params {expand[]} data.refunds}
            payment_intents {lappend params {expand[]} data.latest_charge.refunds {expand[]} data.payment_method}
        }
        if {$after ne {}} {lappend params starting_after $after}
        set page [$client $resource list -params $params]
        foreach object [dict get $page data] {
            if {[dict getdef $object customer {}] ne $customer} {error "Stripe customer mismatch"}
        }
        return $page
    }

    # Merge Stripe's two newest-first streams. Each cursor advances only past consumed objects.
    method Transactions {client account after} {
        set sources {payment_intents charges}
        if {$after ne {} && ![regexp {^(pi_[A-Za-z0-9_]+|-|)\.(ch_[A-Za-z0-9_]+|-|)$} $after]} {
            ::ttrek::web::payments::fail 400 "Invalid transactions cursor."
        }
        lassign [split $after .] last(payment_intents) last(charges)
        foreach source $sources {
            set items($source) {}
            set more($source) [expr {$last($source) ne "-"}]
        }
        set rows {}
        while {1} {
            set source {}
            foreach candidate $sources {
                if {$items($candidate) eq {} && $more($candidate)} {
                    set page [my StripePage $client [dict get $account customer] $candidate $last($candidate)]
                    set items($candidate) [dict get $page data]
                    set more($candidate) [dict get $page has_more]
                }
                if {$items($candidate) eq {}} {set last($candidate) -; continue}
                set head [lindex $items($candidate) 0]
                set timestamp [dict getdef $head created 0]
                if {$source eq {} || $timestamp > $newest} {set source $candidate; set newest $timestamp}
            }
            if {$source eq {}} {return [dict create rows $rows next {} cached 0]}
            set object [lindex $items($source) 0]
            set duplicate [expr {$source eq "charges" && [dict getdef $object payment_intent {}] ne {}}]
            if {!$duplicate && [llength $rows] == 10} {
                set next "$last(payment_intents).$last(charges)"
                return [dict create rows $rows next $next cached 0]
            }
            set items($source) [lrange $items($source) 1 end]
            set last($source) [dict get $object id]
            if {$duplicate} {continue}
            lappend rows [my SaveSummary $client $account $source $object {} true]
        }
    }

    method history {uid resource {after {}}} {
        my Payment import_history ImportHistory $uid $resource $after
    }

    method ImportHistory {client uid resource {after {}}} {
        if {$resource ni {transactions subscriptions invoices charges payment_intents payment_methods}} {error "unknown billing resource"}
        set account [my Account $uid]
        set customer [dict getdef $account customer {}]
        if {$customer eq {}} {return [dict create rows {} next {} cached 0]}
        try {
            if {$resource eq "transactions"} {return [my Transactions $client $account $after]}
            set page [my StripePage $client $customer $resource $after]
            set rows {}
            foreach object [dict get $page data] {lappend rows [my SaveSummary $client $account $resource $object {} true]}
            set cursor {}
            if {[dict get $page has_more]} {set cursor [dict get [lindex $rows end] id]}
            return [dict create rows $rows next $cursor cached 0]
        } trap {STRIPE TRANSPORT} {} {
            # Render the last known summaries when Stripe is unavailable.
        } trap {STRIPE HTTP} {message options} {
            if {[lindex [dict get $options -errorcode] 2]<500} {return -options $options $message}
        }
        return [my Cached $account $resource]
    }
}
