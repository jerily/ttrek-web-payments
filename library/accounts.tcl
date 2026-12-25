oo::define ::ttrek::web::payments::Service {
    # Allocate or retrieve the tenant's stable billing account for a host user.
    method Account {uid} {
        if {$uid eq ""} {error "user ID is required"}
        set params [dict create uid $uid]
        set row [lindex [my Select wp_accounts * {uid=:uid} [dict create uid $uid]] 0]
        if {$row ne {}} {return [my OpenAccount $row]}
        dict set params id [::ttrek::web::payments::new_id pacct]
        ::tpersist::db_transaction $db {
            dict set params support_id [::ttrek::web::support_ids::allocate $db ttrek-web-payments $tableSchema payments_billing_account -prefix ACCT]
            my Insert wp_accounts {id :id uid :uid support_id :support_id} $params {tenant uid}
            set row [lindex [my Select wp_accounts * {uid=:uid} [dict create uid $uid]] 0]
        }
        return [my OpenAccount $row]
    }

    # Create one Stripe customer per local account using a durably reserved idempotency key.
    method Customer {client account} {
        if {[dict getdef $account customer ""] ne ""} {return [dict get $account customer]}
        set id [dict get $account id]
        set now [clock seconds]
        set params [dict create id $id now $now]
        my Update wp_accounts {customer_since :now} {id=:id AND customer_since=0} $params
        set row [lindex [my Select wp_accounts {customer,customer_since} {id=:id} [dict create id $id]] 0]
        if {[dict getdef $row customer ""] ne ""} {return [my Unseal [list customer $id] [dict get $row customer]]}
        if {$now - [dict get $row customer_since] >= 82800} {
            ::ttrek::web::payments::fail 409 "Customer creation needs reconciliation."
        }
        set customer [dict get [$client customers create -params [list {metadata[web_payments_account]} $id] \
            -idempotency_key $id] id]
        dict set params customer [my Seal [list customer $id] $customer]
        dict set params tag [my Tag customer $customer]
        my Update wp_accounts {customer :customer customer_tag :tag} {id=:id AND customer IS NULL} \
            [dict filter $params key customer tag id]
        return $customer
    }

    # Associate a verified existing Stripe customer with a host user through a trusted server call.
    method link_customer {uid customer} {
        my Payment link_customer LinkCustomer $uid $customer
    }

    method LinkCustomer {client uid customer} {
        set account [my Account $uid]
        set id [dict get $account id]
        set current [dict getdef $account customer ""]
        if {$current eq $customer && $current ne ""} {return $customer}
        if {$current ne ""} {::ttrek::web::payments::fail 409 "Billing account already has a Stripe customer."}
        set record [$client customers retrieve $customer]
        set owner [dict getdef $record metadata web_payments_account ""]
        if {[dict get $record id] ne $customer || [dict getdef $record deleted 0] ||
            [dict get $record livemode] != $live || ($owner ne "" && $owner ne $id)} {
            ::ttrek::web::payments::fail 409 "Customer is unavailable for this billing account."
        }
        set tag [my Tag customer $customer]
        set params [dict create id $id tag $tag encrypted [my Seal [list customer $id] $customer] owner $owner]
        ::tpersist::db_transaction $db {
            set linked [my Target -customer_id $customer]
            if {$linked ne {} && [dict get $linked id] ne $id} {
                ::ttrek::web::payments::fail 409 "Customer is already linked to another user."
            }
            set saved [my Update wp_accounts {customer :encrypted customer_tag :tag} \
                {id=:id AND (customer IS NULL OR customer_tag=:tag) AND (customer_since=0 OR id=:owner)} \
                $params {id}]
            if {$saved eq {}} {::ttrek::web::payments::fail 409 "Customer mapping changed or awaits reconciliation."}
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
            id [::ttrek::web::payments::new_id credit] now [clock seconds]]
        ::tpersist::db_transaction $db {
            set inserted [my Insert wp_ledger {id :id account :account reference :reference delta :delta created_at :now} \
                $params {tenant reference}]
            if {!$inserted} {
                set old [lindex [my Select wp_ledger {account,delta} {reference=:reference} \
                    [dict filter $params key reference]] 0]
                if {[dict get $old account] ne $account || [dict get $old delta] != -$quantity} {
                    ::ttrek::web::payments::fail 409 "Usage ID already belongs to a different debit."
                }
            } elseif {[my Update wp_accounts {balance balance+:delta} {id=:account AND balance+:delta>=0} \
                [dict filter $params key delta account] {id} account] eq {}} {
                ::ttrek::web::payments::fail 409 "Insufficient credits."
            }
            set balance [my balance $uid]
        }
        return $balance
    }
}

# Debit credits once for a host-generated use_ KSUID.
proc ::ttrek::web::payments::spend_credits {service uid quantity usageId} {
    $service spend $uid $quantity $usageId
}

# Link a pre-existing Stripe customer after the host has established ownership.
proc ::ttrek::web::payments::link_customer {service uid customerId} {
    $service link_customer $uid $customerId
}
