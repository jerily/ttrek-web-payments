oo::define ::web::payments::Service {
    # Credit a settled purchase once, using the amount and credit count reserved before submission.
    method Credit {order pi} {
        set terms [dict get $order quote]
        if {[dict get $pi status] ne "succeeded" || [dict get $pi amount_received] != [dict get $terms amount] ||
            [dict get $pi currency] ne [dict get $terms currency]} {
            ::web::payments::fail 409 "Received payment does not match the authorized purchase."
        }
        set params [dict create job [dict get $order id] account [dict get $order account] reference [dict get $pi id] \
            amount [dict get $terms credits] id [::web::payments::new_id credit] now [clock seconds]]
        if {[dict get $params amount]>0} {
            set saved [my Sql {INSERT INTO wp_ledger (id,tenant,account,reference,delta,created_at)
                VALUES (:id,:tenant,:account,:reference,:amount,:now) ON CONFLICT (tenant,reference) DO NOTHING RETURNING id} $params]
            if {$saved ne {}} {
                my Sql {UPDATE wp_accounts SET balance=balance+:amount,
                    armed=CASE WHEN balance+:amount>=minimum THEN 1 WHEN reload_id=:job THEN 0 ELSE armed END
                    WHERE tenant=:tenant AND id=:account} $params
            }
        }
        my Sql {UPDATE wp_orders SET status='paid',claim='',lease_until=0 WHERE tenant=:tenant AND id=:job} $params
        my Sql {UPDATE wp_accounts SET reload_id='',notice='' WHERE tenant=:tenant AND id=:account AND reload_id=:job} $params
    }

    # Authenticate Stripe's original bytes and atomically record the receipt and its effects.
    method webhook {bytes signature} {
        set event [::stripe::construct_event $bytes $signature $webhookSecret]
        if {![dict exists $event data object] || ![string is boolean -strict [dict getdef $event livemode ""]] ||
            ![string is wideinteger -strict [dict getdef $event created ""]]} {
            ::web::payments::fail 400 "Invalid Stripe event envelope."
        }
        if {[dict get $event livemode] != $live} {::web::payments::fail 400 "Wrong Stripe mode."}
        set object [dict get $event data object]
        set type [dict get $event type]
        set name [dict getdef $object object ""]
        if {$name eq ""} {::web::payments::fail 400 "Invalid Stripe event object."}
        if {[dict getdef $object id ""] eq ""} {return}
        set customer [dict getdef $object customer ""]
        if {[dict exists $customer id]} {set customer [dict get $customer id]}
        if {$customer eq ""} {
            if {$type eq "payment_method.detached"} {
                my Sql {DELETE FROM wp_billing WHERE tenant=:tenant AND resource='payment_methods' AND external_id=:tag} \
                    [dict create tag [my Tag payment_methods [dict get $object id]]]
            }
            return
        }
        set account [my Target -customer_id $customer]
        if {$account eq {}} {return}
        set params [dict create id [::web::payments::new_id receipt] event [dict get $event id] \
            type $type now [clock seconds] account [dict get $account id] order [dict getdef $object metadata web_payments_order ""]]
        ::tpersist::db_transaction $db {
            if {[my Sql {INSERT INTO wp_events (id,tenant,external_id,event_type,received_at)
                VALUES (:id,:tenant,:event,:type,:now) ON CONFLICT (tenant,external_id) DO NOTHING RETURNING id} $params] eq {}} {return}
            set resources {subscription subscriptions invoice invoices payment_intent payment_intents
                charge charges payment_method payment_methods}
            if {[dict exists $resources $name]} {
                my SaveSummary $account [dict get $resources $name] $object [dict get $event created]
            }
            set order [lindex [my Sql {SELECT * FROM wp_orders WHERE tenant=:tenant AND id=:order AND account=:account} $params] 0]
            if {$order eq {}} {return}
            set kind [dict get $order kind]
            if {$name eq "payment_intent" && $kind in {reload payment}} {
                my BindRemote [dict get $order id] [dict get $object id]
                if {$type eq "payment_intent.succeeded"} {
                    my Credit $order $object
                } elseif {$kind eq "reload" && $type in {payment_intent.payment_failed payment_intent.requires_action payment_intent.canceled}
                    && [dict get $order status] ne "paid"} {
                    my ReloadResponse $order $object
                }
            } elseif {$name eq "setup_intent" && $kind eq "setup" && $type eq "setup_intent.succeeded"} {
                my BindRemote [dict get $order id] [dict get $object id]
                my Sql {UPDATE wp_orders SET status='complete' WHERE tenant=:tenant AND id=:order} $params
            }
        }
    }

    # Return the original off-session intent for its owner to complete bank authentication.
    method recover {uid} {
        set account [my Account $uid]
        set id [dict get $account reload_id]
        set row [lindex [my Sql {SELECT remote FROM wp_orders WHERE tenant=:tenant AND id=:id
            AND account=:account AND status='action_required'} [dict create id $id account [dict get $account id]]] 0]
        if {$row eq {}} {::web::payments::fail 404 "No reload requires confirmation."}
        set pi [$stripe payment_intents retrieve [dict get $row remote]]
        if {[dict get $pi customer] ne [dict get $account customer]} {::web::payments::fail 404 "Payment not found."}
        if {[dict get $pi status] ne "requires_action"} {
            my ReloadResponse [dict create id $id] $pi
            return [dict create mode complete]
        }
        return [dict create mode action client_secret [dict get $pi client_secret]]
    }
}
