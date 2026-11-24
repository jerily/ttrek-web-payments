oo::define ::web::payments::Service {
    # Allocate or retrieve the tenant's stable billing account for a host user.
    method Account {uid} {
        if {$uid eq ""} {error "user ID is required"}
        set params [dict create uid $uid]
        set row [lindex [my Sql {SELECT * FROM wp_accounts WHERE tenant=:tenant AND uid=:uid} $params] 0]
        if {$row ne {}} {return [my OpenAccount $row]}
        dict set params id [::web::payments::new_id pacct]
        my Sql {INSERT INTO wp_accounts (id,tenant,uid) VALUES (:id,:tenant,:uid)
                ON CONFLICT (tenant,uid) DO NOTHING} $params
        return [my OpenAccount [lindex [my Sql {SELECT * FROM wp_accounts WHERE tenant=:tenant AND uid=:uid} $params] 0]]
    }

    # Create one Stripe customer per local account using a durably reserved idempotency key.
    method Customer {account} {
        if {[dict getdef $account customer ""] ne ""} {return [dict get $account customer]}
        set id [dict get $account id]
        set now [clock seconds]
        set params [dict create id $id now $now]
        set row [lindex [my Sql {UPDATE wp_accounts SET customer_since=CASE WHEN customer_since=0 THEN :now
                ELSE customer_since END WHERE tenant=:tenant AND id=:id RETURNING customer,customer_since} $params] 0]
        if {[dict getdef $row customer ""] ne ""} {return [my Unseal [list customer $id] [dict get $row customer]]}
        if {$now - [dict get $row customer_since] >= 82800} {
            ::web::payments::fail 409 "Customer creation needs reconciliation."
        }
        set customer [dict get [$stripe customers create -params [list {metadata[web_payments_account]} $id] \
            -idempotency_key $id] id]
        dict set params customer [my Seal [list customer $id] $customer]
        dict set params tag [my Tag customer $customer]
        my Sql {UPDATE wp_accounts SET customer=:customer,customer_tag=:tag WHERE tenant=:tenant AND id=:id AND customer IS NULL} $params
        return $customer
    }

    # Associate a verified existing Stripe customer with a host user through a trusted server call.
    method link_customer {uid customer} {
        set account [my Account $uid]
        set id [dict get $account id]
        set current [dict getdef $account customer ""]
        if {$current eq $customer && $current ne ""} {return $customer}
        if {$current ne ""} {::web::payments::fail 409 "Billing account already has a Stripe customer."}
        set record [$stripe customers retrieve $customer]
        set owner [dict getdef $record metadata web_payments_account ""]
        if {[dict get $record id] ne $customer || [dict getdef $record deleted 0] ||
            [dict get $record livemode] != $live || ($owner ne "" && $owner ne $id)} {
            ::web::payments::fail 409 "Customer is unavailable for this billing account."
        }
        set tag [my Tag customer $customer]
        set params [dict create id $id tag $tag encrypted [my Seal [list customer $id] $customer] owner $owner]
        ::tpersist::db_transaction $db {
            set linked [my Target -customer_id $customer]
            if {$linked ne {} && [dict get $linked id] ne $id} {
                ::web::payments::fail 409 "Customer is already linked to another user."
            }
            set saved [my Sql {UPDATE wp_accounts SET customer=:encrypted,customer_tag=:tag WHERE tenant=:tenant
                AND id=:id AND (customer IS NULL OR customer_tag=:tag) AND (customer_since=0 OR id=:owner)
                RETURNING id} $params]
            if {$saved eq {}} {::web::payments::fail 409 "Customer mapping changed or awaits reconciliation."}
        }
        return $customer
    }

    # Return the application's credit balance without exposing account credentials.
    method balance {uid} {return [dict get [my Account $uid] balance]}

    # Record an idempotent debit, rejecting insufficient funds and conflicting reuse of a usage ID.
    method spend {uid quantity reference} {
        if {![regexp {^[1-9][0-9]{0,8}$} $quantity] || ![regexp {^use_[0-9A-Za-z]{27}$} $reference]} {
            error "expected positive credits and a use_ KSUID"
        }
        set account [dict get [my Account $uid] id]
        set params [dict create account $account reference $reference delta [expr {-$quantity}] \
            id [::web::payments::new_id credit] now [clock seconds]]
        ::tpersist::db_transaction $db {
            set inserted [my Sql {INSERT INTO wp_ledger (id,tenant,account,reference,delta,created_at)
                VALUES (:id,:tenant,:account,:reference,:delta,:now)
                ON CONFLICT (tenant,reference) DO NOTHING RETURNING id} $params]
            if {$inserted eq {}} {
                set old [lindex [my Sql {SELECT account,delta FROM wp_ledger WHERE tenant=:tenant AND reference=:reference} $params] 0]
                if {[dict get $old account] ne $account || [dict get $old delta] != -$quantity} {
                    ::web::payments::fail 409 "Usage ID already belongs to a different debit."
                }
            } elseif {[my Sql {UPDATE wp_accounts SET balance=balance+:delta WHERE tenant=:tenant
                    AND id=:account AND balance+:delta>=0 RETURNING id} $params] eq {}} {
                ::web::payments::fail 409 "Insufficient credits."
            }
            set balance [my balance $uid]
        }
        return $balance
    }
}

# Debit credits once for a host-generated use_ KSUID.
proc ::web::payments::spend_credits {service uid quantity usageId} {
    $service spend $uid $quantity $usageId
}

# Link a pre-existing Stripe customer after the host has established ownership.
proc ::web::payments::link_customer {service uid customerId} {
    $service link_customer $uid $customerId
}
