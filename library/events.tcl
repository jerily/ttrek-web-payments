oo::define ::ttrek::web::payments::Service {
    # Credit a settled purchase once, using the amount and credit count reserved before submission.
    method Credit {order pi uid} {
        set terms [dict get $order quote]
        if {[dict get $pi status] ne "succeeded" || [dict get $pi amount_received] != [dict get $terms amount] ||
            [dict get $pi currency] ne [dict get $terms currency]} {
            ::ttrek::web::payments::fail 409 "Received payment does not match the authorized purchase."
        }
        set params [dict create job [dict get $order id] account [dict get $order account] reference [dict get $pi id] \
            amount [dict get $terms credits] id [::ttrek::web::payments::new_id credit] now [clock seconds]]
        if {[dict get $params amount]>0} {
            set saved [my Insert wp_ledger {id :id account :account reference :reference delta :amount created_at :now} \
                [dict remove $params job] {tenant reference}]
            if {$saved} {
                set account [dict get $params account]
                set totals [lindex [my Update wp_accounts {balance balance+:amount} {id=:account} \
                    [dict create amount [dict get $params amount] account $account] {balance,minimum,reload_id} account] 0]
                if {[dict get $totals balance] >= [dict get $totals minimum]} {
                    my Update wp_accounts {armed 1} {id=:account} [dict create account $account]
                } elseif {[dict get $totals reload_id] eq [dict get $params job]} {
                    my Update wp_accounts {armed 0} {id=:account} [dict create account $account]
                }
            }
        }
        set changed [my Update wp_orders {status 'paid' claim '' lease_until 0} {id=:job AND status<>'paid'} \
            [dict filter $params key job] id job]
        if {$changed ne {} && $paymentSettled ne {} && [dict get $order kind] eq "payment" && [dict get $order offer] eq {}} {
            {*}$paymentSettled $uid [dict get $order id]
        }
        my Update wp_accounts {reload_id '' notice ''} {id=:account AND reload_id=:job} \
            [dict filter $params key account job]
    }

    # Refresh the currently attached card even if its attachment webhook was missed.
    method SyncIntentCard {client account customer intent {fresh false}} {
        set card [my IntentCard $client $customer $intent $fresh]
        if {$card ne {}} {my SaveSummary $client $account payment_methods $card}
    }

    method IntentCard {client customer intent {fresh false}} {
        set method [dict getdef $intent payment_method ""]
        if {$method eq ""} {return}
        set card $method
        if {[dict exists $card id]} {set method [dict get $card id]}
        # A webhook snapshot may predate a detachment. Only trust an expansion from a fresh retrieval.
        if {!$fresh || ![dict exists $card id]} {
            try {
                set card [$client customers retrieve_payment_method $customer $method]
            } trap {STRIPE HTTP 404} {} {return}
        }
        if {[dict get $card id] eq $method && [dict getdef $card customer ""] eq $customer && [dict get $card type] eq "card"} {
            return $card
        }
    }

    # Authenticate Stripe's original bytes and atomically record the receipt and its effects.
    method webhook {bytes signature} {
        set receivedAt [clock seconds]
        if {$webhookSecret eq {}} {::ttrek::web::payments::fail 503 "Webhook signing secret is required."}
        set event [::stripe::construct_event $bytes $signature $webhookSecret]
        if {[dict getdef $event id {}] eq {} || [dict getdef $event type {}] eq {} || ![dict exists $event data object] ||
            ![string is boolean -strict [dict getdef $event livemode ""]] ||
            ![string is wideinteger -strict [dict getdef $event created ""]]} {
            ::ttrek::web::payments::fail 400 "Invalid Stripe event envelope."
        }
        if {[dict get $event livemode] != $live} {::ttrek::web::payments::fail 400 "Wrong Stripe mode."}
        set receipt [dict create event_id [dict get $event id] event_type [dict get $event type] \
            received_at [clock format $receivedAt -gmt 1 -format {%Y-%m-%dT%H:%M:%SZ}]]
        # A closed log channel must not interrupt payment processing.
        catch {puts stderr "ttrek-web-payments webhook: [::tjson::typed_to_json [::ttrek::web::payments::strings $receipt]]"}
        # Execute the listener with the existing webhook grant. Its arguments and client stay in the host.
        set child [interp create -safe]
        set recorded 0
        try {
            set backend [namespace code [list my AcceptDelivery [info level] $event]]
            interp alias $child payments {} ::ttrek::web::payments::safe_interp_payments $prefix {expr true} webhook $backend
            $child eval [list set event [dict filter $event key id type created livemode]]
            interp limit $child command -value 10000
            interp limit $child time -seconds [expr {[clock seconds] + 30}]
            if {$webhookHandler eq "payments record_event"} {
                $child eval $webhookHandler
            } else {
                ::tpersist::db_transaction $db {
                    set code [catch {$child eval $webhookHandler} message options]
                    if {$code == 1} {return -options $options $message}
                    if {$code != 0 || !$recorded} {error "Webhook listener did not record the event."}
                }
            }
        } finally {interp delete $child}
    }

    method AcceptDelivery {frame event} {
        upvar #$frame recorded recorded
        if {!$recorded} {
            my RecordDelivery $stripe $event
            set recorded 1
        }
    }

    method RecordDelivery {client event} {
        set object [dict get $event data object]
        set type [dict get $event type]
        set name [dict getdef $object object ""]
        if {$name eq ""} {::ttrek::web::payments::fail 400 "Invalid Stripe event object."}
        if {[dict getdef $object id ""] eq ""} {return}
        if {$name eq "refund"} {
            set charge [dict getdef $object charge {}]
            if {$charge eq {}} {return}
            set id $charge
            if {[dict exists $charge id]} {set id [dict get $charge id]}
            set object [$client charges retrieve $id -params {{expand[]} refunds}]
            if {[dict get $object id] ne $id} {error "Stripe refund charge mismatch"}
            set name charge
        }
        set customer [dict getdef $object customer ""]
        if {[dict exists $customer id]} {set customer [dict get $customer id]}
        if {$type eq "payment_method.detached" && $name eq "payment_method"} {
            if {$customer eq {}} {set customer [dict getdef $event data previous_attributes customer {}]}
            if {$customer eq {}} {
                set tag [my Tag payment_methods [dict get $object id]]
                set row [lindex [my Select wp_billing account {resource='payment_methods' AND external_id=:tag} [list tag $tag]] 0]
                if {$row eq {}} {return}
                set account [dict create id [dict get $row account]]
            } else {
                set account [my Target -customer_id $customer]
            }
            if {$account ne {}} {my RunWebhook $account $event $type $name $object {}}
            return
        }
        if {$customer eq {}} {return}
        set account [my Target -customer_id $customer]
        if {$account eq {}} {return}
        set records {}
        if {![llength [my Select wp_events id {external_id=:event} [list event [dict get $event id]]]]} {
            set resources {subscription subscriptions invoice invoices payment_intent payment_intents charge charges payment_method payment_methods}
            if {[dict exists $resources $name]} {
                set resource [dict get $resources $name]
                set summary [lindex [my PrepareSummary $client $resource $object] 0]
                if {$type eq "payment_intent.payment_failed"} {dict set summary failed_attempt [dict get $event id]}
                lappend records [list $resource $object $summary]
            }
            if {$name eq "charge" && ($type eq "charge.refunded" || [string match "refund.*" $type])} {
                set pi [dict getdef $object payment_intent {}]
                if {$pi ne {}} {
                    set intent [$client payment_intents retrieve $pi -params {{expand[]} latest_charge.refunds}]
                    if {[dict get $intent id] ne $pi || [dict get $intent customer] ne $customer} {error "Stripe refund payment mismatch"}
                    lappend records [list payment_intents $intent [lindex [my PrepareSummary $client payment_intents $intent] 0]]
                }
            }
            if {$type in {payment_intent.succeeded setup_intent.succeeded}} {
                set order [lindex [my Select wp_orders {kind,quote} {id=:id AND account=:owner} \
                    [list id [dict getdef $object metadata web_payments_order {}] owner [dict get $account id]]] 0]
                if {$order ne {} && ([dict get $order kind] eq "setup" || [dict exists $order quote setup_future_usage])} {
                    set card [my IntentCard $client $customer $object]
                    if {$card ne {}} {lappend records [list payment_methods $card [::ttrek::web::payments::summary payment_methods $card]]}
                }
            }
        }
        my RunWebhook $account $event $type $name $object $records
        if {$name eq "subscription" || ($type in {payment_method.attached setup_intent.succeeded payment_intent.succeeded} &&
            ![dict exists [my StoredGroups $account] groups])} {my UpdateGroups [my OpenAccount $account] [my StoredCatalog]}
        if {$type eq "payment_intent.succeeded" && $name eq "payment_intent"} {
            my IssueInvoice $client $account [dict getdef $object metadata web_payments_order {}] [dict get $object id] $customer
        } elseif {$type eq "invoice.paid" && $name eq "invoice" && [dict getdef $object status {}] eq "paid" &&
            [dict getdef $object billing_reason {}] eq "subscription_create"} {
            my RestoreAutomatic3DS $client $account $object $customer
        }
    }

    # The verified delivery is captured in the alias. Listener code cannot replace it or retain the grant.
    method RunWebhook {account event type name object records} {
        my ApplyEvent $account $event $type $name $object $records
        # A hosted app commits its own idempotent receipt. Deliver the verified
        # success even when the shopper reconciled the payment before the webhook.
        if {$webhookSettled ne {} && $type eq "payment_intent.succeeded" && [dict get $object object] eq "payment_intent"} {
            set checkout [dict getdef $object metadata web_payments_order {}]
            set matched [my Select wp_orders id {account=:owner AND id=:id AND remote=:intent AND status='paid' AND kind='payment' AND offer=''} \
                [dict create owner [dict get $account id] id $checkout intent [dict get $object id]]]
            if {$matched ne {}} {{*}$webhookSettled [dict get $account uid] $checkout}
        }
    }

    # Local-only effect of payments record_event. The event receipt commits with its projections.
    method ApplyEvent {account event type name object records} {
        set params [dict create id [::ttrek::web::payments::new_id receipt] event [dict get $event id] \
            type $type now [clock seconds] account [dict get $account id] order [dict getdef $object metadata web_payments_order ""]]
        ::tpersist::db_transaction $db {
            if {![my Insert wp_events {id :id external_id :event event_type :type received_at :now} \
                [dict filter $params key id event type now] {tenant external_id}]} {return}
            if {$type eq "payment_method.detached"} {
                my StoreSummary $account payment_methods $object {} [dict get $event created] 1
                return
            }
            foreach record $records {
                lassign $record resource item summary
                my StoreSummary $account $resource $item $summary [dict get $event created]
            }
            set order [lindex [my Select wp_orders {*} {id=:order AND account=:account} \
                [dict filter $params key order account]] 0]
            if {$type eq "invoice.payment_failed" && $name eq "invoice"} {
                my StoreSummary $account invoice_attempts $object [dict get $event id] [dict get $event created]
            }
            if {($type eq "invoice.payment_failed" && $name eq "invoice" &&
                 [dict getdef $event request id {}] eq {} && [dict getdef $object attempt_count 0] > 0 &&
                 [dict getdef $object collection_method {}] eq "charge_automatically" &&
                 [dict getdef $object billing_reason {}] in {subscription_cycle subscription_threshold automatic_pending_invoice_item_invoice}) ||
                ($type eq "payment_intent.payment_failed" && $name eq "payment_intent" && [dict getdef $order kind {}] eq "reload" &&
                 ![dict getdef $order quote buyer_confirmation 0])} {
                set failureId [dict get $object id]
                if {$name eq "invoice"} {
                    # Manual retries after the first attempt do not advance Stripe's retry schedule.
                    append failureId / [dict get $object attempt_count]
                    my StoreSummary $account failed_invoices $object [dict get $event id] [dict get $event created]
                }
                set amount [dict getdef $object amount_due [dict getdef $object amount 0]]
                set at [dict get $event created]
                set failure [dict create label [dict getdef $object number [dict get $object id]] status payment_failed \
                    created [::ttrek::web::payments::day $at] detail [::ttrek::web::payments::money $amount [dict get $object currency]]]
                set tag [my Tag payment_failures $failureId]
                if {![llength [my Select wp_billing id {resource='payment_failures' AND external_id=:tag} [list tag $tag]]]} {
                    my StoreSummary $account payment_failures [dict create id $failureId created $at] $failure $at
                }
            }
            if {$order eq {}} {return}
            set kind [dict get $order kind]
            if {$name eq "payment_intent" && $kind in {reload payment}} {
                my BindRemote [dict get $order id] [dict get $object id]
                if {$type eq "payment_intent.succeeded"} {
                    my Credit $order $object [dict get $account uid]
                } elseif {$kind eq "reload" && $type in {payment_intent.payment_failed payment_intent.requires_action payment_intent.canceled}
                    && [dict get $order status] ne "paid"} {
                    my ReloadResponse $order $object
                }
            } elseif {$name eq "subscription" && $kind eq "subscription"} {
                my BindRemote [dict get $order id] [dict get $object id]
            } elseif {$name eq "setup_intent" && $kind eq "setup" && $type eq "setup_intent.succeeded"} {
                my BindRemote [dict get $order id] [dict get $object id]
                my Update wp_orders {status 'complete'} {id=:order} [dict filter $params key order]
            }
        }
    }

    method confirm_reload {uid} {
        set account [my Account $uid]
        set step [my recover $uid]
        return [dict merge $step [dict create id [dict get $account reload_id] publishable_key [dict get $config stripe_publishable_key]]]
    }

    # Return the original off-session intent for its owner to complete bank authentication.
    method recover {uid} {
        my Payment confirm_reload ConfirmReload $uid
    }

    method ConfirmReload {client uid} {
        set account [my Account $uid]
        set id [dict get $account reload_id]
        set row [lindex [my Select wp_orders {remote,quote} {id=:id AND account=:account AND status='action_required'} \
            [dict create id $id account [dict get $account id]]] 0]
        if {$row eq {}} {::ttrek::web::payments::fail 404 "No reload requires confirmation."}
        set pi [$client payment_intents retrieve [dict get $row remote]]
        if {[dict get $pi customer] ne [dict get $account customer]} {::ttrek::web::payments::fail 404 "Payment not found."}
        if {[dict get $pi status] ne "requires_action"} {
            my ReloadResponse [dict create id $id] $pi
            return [dict create mode complete]
        }
        set terms [dict get $row quote]
        dict set terms buyer_confirmation 1
        my Update wp_orders {quote :terms} {id=:id AND account=:owner} [list id $id owner [dict get $account id] terms $terms]
        return [dict create mode action client_secret [dict get $pi client_secret]]
    }
}
