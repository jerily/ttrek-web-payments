oo::define ::ttrek::web::payments::Service {
    # A subscription created elsewhere can carry the group on any of its prices.
    method InGroup {client subscription group} {
        if {[dict getdef $subscription metadata subscription_group {}] eq $group} {return 1}
        set items [dict getdef $subscription items {}]
        while {1} {
            foreach item [dict getdef $items data {}] {
                set price [dict getdef $item price {}]
                if {[dict getdef $price metadata subscription_group {}] eq $group} {return 1}
                if {[dict exists $price id]} {
                    foreach offer [dict values $fileOffers] {
                        if {[dict get $offer id] eq [dict get $price id] && [dict get $offer subscription_group] eq $group} {return 1}
                    }
                }
            }
            if {![dict getdef $items has_more 0]} {return 0}
            set items [$client subscription_items list -params [list subscription [dict get $subscription id] \
                limit 100 starting_after [dict get [lindex [dict get $items data] end] id]]]
        }
    }

    # Read the durable claim before paging Stripe. A later release compares its original order ID.
    method GroupState {client account group} {
        set owner [dict get $account id]
        set claim [lindex [my Select wp_subscription_groups id {account=:account AND group_key=:group} \
            [dict create account $owner group $group]] 0]
        set order [dict getdef $claim id {}]
        set customer [dict getdef $account customer {}]
        set state [dict create state available claim $order remote {}]
        if {$customer eq {}} {return $state}
        set local {}
        if {$order ne {}} {
            set local [lindex [my Select wp_orders {remote,created_at,sent_at} {account=:account AND id=:id} \
                [dict create account $owner id $order]] 0]
        }
        set params [list customer $customer status all limit 100]
        set terminal 0
        set matches 0
        while {1} {
            set page [$client subscriptions list -params $params]
            foreach sub [dict get $page data] {
                if {[dict get $sub customer] ne $customer} {error "Stripe customer mismatch"}
                set mine [expr {$order ne {} && ([dict getdef $sub metadata web_payments_order {}] eq $order ||
                    [dict getdef $local remote {}] eq [dict get $sub id])}]
                if {$mine} {dict set state remote [dict get $sub id]}
                set status [dict get $sub status]
                if {$status in {canceled incomplete_expired}} {
                    if {$mine} {set terminal 1}
                    continue
                }
                if {!$mine && ![my InGroup $client $sub $group]} {continue}
                dict set state subscription $sub
                incr matches
                dict set state state occupied
                if {$mine && $status eq "incomplete"} {
                    dict set state state pending
                }
            }
            if {![dict get $page has_more]} {break}
            dict set params starting_after [dict get [lindex [dict get $page data] end] id]
        }
        if {$matches > 1} {return [dict replace $state state conflict remote {}]}
        if {$matches} {return $state}
        # A lost create may still be in flight even if the list is empty. Give even a
        # last-minute submission a day to settle, then allow a new order after reconciliation.
        if {$order ne {} && !$terminal} {
            set deadline [expr {max([dict get $local created_at],[dict get $local sent_at])+86400}]
            if {[dict getdef $local remote {}] ne {} || [clock seconds] < $deadline} {dict set state state pending}
        }
        return $state
    }

    method StoredGroups {account} {
        if {[dict getdef $account group_summary {}] eq {}} {return {}}
        my Unseal [list groups [dict get $account id]] [dict get $account group_summary]
    }

    # Safe interpreter callers can inspect only their own account and resume their own order.
    method group_status {uid group {refresh false}} {
        if {$uid eq {}} {::ttrek::web::payments::fail 403 "Sign in to view billing."}
        if {![regexp {^[A-Za-z0-9_-]{1,128}$} $group]} {::ttrek::web::payments::fail 422 "Invalid subscription group."}
        set row [lindex [my Select wp_accounts * {uid=:uid} [dict create uid $uid]] 0]
        if {$row eq {}} {return [dict create state available]}
        if {$refresh} {return [dict filter [my BillingGroup [my OpenAccount $row] $group] key state checkout_url]}
        set snapshot [my StoredGroups $row]
        if {[dict exists $snapshot groups $group]} {return [dict get $snapshot groups $group]}
        if {[dict getdef $row customer {}] ne {}} {return [dict create state unavailable]}
        return [dict create state available]
    }

    method BillingGroup {account group} {
        my Payment sync_subscription_group SyncBillingGroup $account $group
    }

    method SyncBillingGroup {client account group} {
        try {
            set state [my GroupState $client $account $group]
        } trap STRIPE {} {return [dict create state unavailable]}
        if {[dict get $state state] eq "pending"} {dict set state checkout_url $prefix/orders/[dict get $state claim]}
        return $state
    }

    method ReleaseGroup {order} {
        set delete [my Scoped [::tpersist::db_delete [my Table wp_subscription_groups]] {id=:id}]
        ::tpersist::db_execute $db $delete -params [dict create id $order]
    }

    # Called in the transaction that records the first submission, before the Stripe create.
    method ReserveGroup {owner group order state} {
        if {[dict get $state state] ne "available" &&
            !([dict get $state state] eq "pending" && [dict get $state claim] eq $order)} {
            ::ttrek::web::payments::fail 409 "You already have a subscription or checkout for this plan group. Open Billing to manage it."
        }
        if {[dict get $state state] eq "available" && [dict get $state claim] ne {}} {my ReleaseGroup [dict get $state claim]}
        set params [dict create id $order account $owner group $group]
        my Insert wp_subscription_groups {id :id account :account group_key :group} $params {tenant account group_key}
        set claim [lindex [my Select wp_subscription_groups id {account=:account AND group_key=:group} \
            [dict remove $params id]] 0]
        if {[dict get $claim id] ne $order} {
            ::ttrek::web::payments::fail 409 "Another checkout has reserved this plan group. Open Billing to continue."
        }
    }
}
