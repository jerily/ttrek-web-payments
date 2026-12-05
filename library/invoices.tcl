oo::define ::ttrek::web::payments::Service {
    # Resume issuance when a previous create attempt has no locally recorded invoice ID.
    method FindOrderInvoice {customer order started} {
        set params [list customer $customer {created[gte]} [expr {$started - 300}] limit 100]
        while {1} {
            set page [$stripe invoices list -params $params]
            foreach invoice [dict get $page data] {
                if {[dict getdef $invoice metadata web_payments_order {}] eq $order} {return $invoice}
            }
            if {![dict get $page has_more]} {return {}}
            dict set params starting_after [dict get [lindex [dict get $page data] end] id]
        }
    }

    # Fulfillment commits first. A redelivered success resumes this work even if its event was recorded.
    method IssueInvoice {account order pi customer} {
        if {$order eq {}} {return}
        set params [dict create id $order account [dict get $account id] remote $pi]
        set owned {id=:id AND account=:account AND remote=:remote AND status='paid' AND invoice_issued=0}
        set row [lindex [my Select wp_orders {invoice_description,invoice_started_at,invoice_id,quote} $owned $params] 0]
        if {[dict getdef $row invoice_description {}] eq {}} {return}
        set description [dict get $row invoice_description]
        set amount [dict get $row quote amount]
        set currency [dict get $row quote currency]
        set id [dict getdef $row invoice_id {}]
        if {$id eq {}} {
            set started [dict get $row invoice_started_at]
            set invoice {}
            if {$started} {
                set invoice [my FindOrderInvoice $customer $order $started]
            } else {
                my Update wp_orders {invoice_started_at :now} "$owned AND invoice_started_at=0" [dict merge $params [list now [clock seconds]]]
            }
            if {$invoice eq {}} {
                set invoice [$stripe invoices create -idempotency_key hosted_invoice_$order -params [list customer $customer \
                    currency $currency auto_advance false collection_method charge_automatically \
                    pending_invoice_items_behavior exclude {automatic_tax[enabled]} false {metadata[web_payments_order]} $order]]
            }
            set id [dict get $invoice id]
            set bound [my Update wp_orders {invoice_id :invoice} "$owned AND (invoice_id IS NULL OR invoice_id=:invoice)" \
                [dict merge $params [list invoice $id]] id]
            if {$bound eq {}} {
                set current [lindex [my Select wp_orders {invoice_id,invoice_issued} {id=:id AND account=:account AND remote=:remote} $params] 0]
                if {[dict get $current invoice_issued]} {return}
                set id [dict get $current invoice_id]
            }
        }
        set invoice [$stripe invoices retrieve $id]
        if {[dict get $invoice customer] ne $customer || [dict getdef $invoice metadata web_payments_order {}] ne $order} {
            error "Invoice does not match the billing order"
        }
        if {[dict get $invoice status] eq "draft"} {
            if {[dict get $invoice collection_method] ne "charge_automatically"} {
                set invoice [$stripe invoices update $id -idempotency_key collection_$order \
                    -params {collection_method charge_automatically auto_advance false}]
            }
            if {![llength [dict get $invoice lines data]]} {
                $stripe invoice_items create -idempotency_key line_$order -params [list customer $customer invoice $id \
                    amount $amount currency $currency description $description discountable false]
            }
            set invoice [$stripe invoices retrieve $id]
            if {[dict get $invoice total] != $amount || [dict get $invoice currency] ne $currency ||
                [dict get $invoice amount_due] != $amount} {error "Invoice amount does not match the settled purchase"}
            if {[dict get $invoice status] eq "draft"} {
                set invoice [$stripe invoices finalize $id -idempotency_key finalize_hosted_$order -params {auto_advance false}]
            }
        }
        if {[dict get $invoice status] eq "open" && [dict get $invoice total] == $amount &&
            [dict get $invoice currency] eq $currency && [dict get $invoice amount_remaining] == $amount} {
            set invoice [$stripe invoices attach_payment $id -idempotency_key attach_$order -params [list payment_intent $pi]]
        }
        if {[dict get $invoice status] ne "paid" || [dict get $invoice amount_paid] != $amount ||
            [dict get $invoice currency] ne $currency} {error "Invoice was not settled for the order amount"}
        set payments [$stripe invoice_payments list -params [list invoice $id status paid {payment[type]} payment_intent \
            {payment[payment_intent]} $pi limit 1]]
        set payment [lindex [dict get $payments data] 0]
        if {[dict getdef $payment payment payment_intent {}] ne $pi || [dict get $payment amount_paid] != $amount} {
            error "Invoice payment does not match the settled PaymentIntent"
        }
        ::tpersist::db_transaction $db {
            my SaveSummary $account invoices $invoice
            my Update wp_orders {invoice_issued 1} "$owned AND invoice_id=:invoice" [dict merge $params [list invoice $id]]
        }
    }
}
