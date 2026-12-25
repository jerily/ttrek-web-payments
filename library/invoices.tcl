oo::define ::ttrek::web::payments::Service {
    method InvoiceRecord {account record} {
        set owner [dict get $account id]
        set row [lindex [my Select wp_billing {external_id,summary} {account=:owner AND id=:id AND resource='invoices' AND removed=0} \
            [list owner $owner id $record]] 0]
        if {$row eq {}} {::ttrek::web::payments::fail 404 "Invoice unavailable."}
        my Unseal [list billing $owner invoices [dict get $row external_id]] [dict get $row summary]
    }

    method InvoiceMarker {account resource invoice} {
        set owner [dict get $account id]
        set tag [my Tag $resource $invoice]
        set row [lindex [my Select wp_billing summary {account=:owner AND resource=:resource AND external_id=:tag} \
            [list owner $owner resource $resource tag $tag]] 0]
        if {$row ne {}} {return [my Unseal [list billing $owner $resource $tag] [dict get $row summary]]}
        return {}
    }

    # Freeze this buyer's invoice balance in a regular checkout. Stripe owns the existing intent.
    method pay_invoice {uid record} {
        set account [my Account $uid]
        set invoice [my InvoiceRecord $account $record]
        set amount [dict getdef $invoice amount_remaining 0]
        if {[dict get $invoice status] ne "open" || $amount <= 0 ||
            [my InvoiceMarker $account failed_invoices [dict get $invoice id]] eq {}} {
            ::ttrek::web::payments::fail 409 "This invoice is no longer available for payment."
        }
        my NewCheckout $uid invoice {} [dict get $invoice label] [dict create invoice_record $record amount $amount currency [dict get $invoice currency]]
    }

    method InvoiceConfirmation {client account row billingId} {
        set terms [dict get $row quote]
        set invoice [my InvoiceRecord $account [dict get $terms invoice_record]]
        set id [dict get $invoice id]
        set current [$client invoices retrieve $id -params {{expand[]} confirmation_secret}]
        if {[dict get $current id] ne $id || [dict get $current customer] ne [dict get $account customer] ||
            [dict get $current livemode] != $live} {::ttrek::web::payments::fail 404 "Invoice unavailable."}
        if {[dict get $current status] eq "paid"} {return {mode complete}}
        if {![my PayableInvoice $current] || [dict get $current amount_remaining] != [dict get $terms amount] ||
            [dict get $current currency] ne [dict get $terms currency]} {::ttrek::web::payments::fail 409 "The invoice changed. Reopen Billing."}
        set secret [dict getdef $current confirmation_secret client_secret {}]
        if {$secret eq {}} {::ttrek::web::payments::fail 409 "This invoice cannot accept a payment right now."}
        set step [dict create mode payment client_secret $secret]
        if {$billingId ni {{} original}} {dict set step payment_method [my VerifiedCard $client $account $billingId]}
        dict set terms previous_failure [my InvoiceMarker $account invoice_attempts $id]
        my Update wp_orders {quote :terms status 'waiting'} {id=:id AND account=:owner} \
            [list terms $terms id [dict get $row id] owner [dict get $account id]]
        return $step
    }

    method InvoiceStatus {account row} {
        set terms [dict get $row quote]
        set invoice [my InvoiceRecord $account [dict get $terms invoice_record]]
        switch -- [dict get $invoice status] {
            paid {return succeeded}
            void - uncollectible {return failed}
        }
        if {[dict get $row status] eq "ready"} {return unbound}
        if {[my InvoiceMarker $account invoice_attempts [dict get $invoice id]] ne [dict getdef $terms previous_failure {}]} {return failed}
        return processing
    }

    # Run after settlement, including on redelivery if the Stripe update failed.
    method RestoreAutomatic3DS {client account invoice customer} {
        set details [dict getdef $invoice parent subscription_details [dict getdef $invoice subscription_details {}]]
        set sid [dict getdef $details subscription [dict getdef $invoice subscription {}]]
        if {[dict exists $sid id]} {set sid [dict get $sid id]}
        if {$sid eq {}} {return}

        # A paid invoice can arrive before the subscription create response.
        set checkout [dict getdef $details metadata web_payments_order {}]
        set row [lindex [my Select wp_orders {id,remote,quote} {account=:account AND kind='subscription' AND
            (remote=:sid OR (remote IS NULL AND id=:checkout AND sent_at>0))} \
            [dict create account [dict get $account id] sid $sid checkout $checkout]] 0]
        if {![dict getdef $row quote request_three_d_secure false] || [dict getdef $row quote three_d_secure_reset false]} {return}

        set order [dict get $row id]
        set sub [$client subscriptions retrieve $sid]
        if {[dict get $sub id] ne $sid || [dict get $sub customer] ne $customer} {error "Invoice subscription mismatch"}
        if {[dict getdef $row remote {}] eq {}} {
            if {[dict getdef $sub metadata web_payments_order {}] ne $order} {error "Subscription checkout mismatch"}
            my BindRemote $order $sid
        }
        if {[dict get $sub status] ni {canceled incomplete_expired} &&
            [dict getdef $sub payment_settings payment_method_options card request_three_d_secure {}] eq "challenge"} {
            $client subscriptions update $sid -idempotency_key automatic_3ds_$order \
                -params {{payment_settings[payment_method_options][card][request_three_d_secure]} automatic}
        }
        set terms [dict get $row quote]
        dict set terms three_d_secure_reset true
        my Update wp_orders {quote :terms} {id=:id AND remote=:sid} [dict create id $order sid $sid terms $terms]
    }

    # Resume issuance when a previous create attempt has no locally recorded invoice ID.
    method FindOrderInvoice {client customer order started} {
        set params [list customer $customer {created[gte]} [expr {$started - 300}] limit 100]
        while {1} {
            set page [$client invoices list -params $params]
            foreach invoice [dict get $page data] {
                if {[dict getdef $invoice metadata web_payments_order {}] eq $order} {return $invoice}
            }
            if {![dict get $page has_more]} {return {}}
            dict set params starting_after [dict get [lindex [dict get $page data] end] id]
        }
    }

    # Fulfillment commits first. A redelivered success resumes this work even if its event was recorded.
    method IssueInvoice {client account order pi customer} {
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
                set invoice [my FindOrderInvoice $client $customer $order $started]
            } else {
                my Update wp_orders {invoice_started_at :now} "$owned AND invoice_started_at=0" [dict merge $params [list now [clock seconds]]]
            }
            if {$invoice eq {}} {
                set invoice [$client invoices create -idempotency_key hosted_invoice_$order -params [list customer $customer \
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
        set invoice [$client invoices retrieve $id]
        if {[dict get $invoice customer] ne $customer || [dict getdef $invoice metadata web_payments_order {}] ne $order} {
            error "Invoice does not match the billing order"
        }
        if {[dict get $invoice status] eq "draft"} {
            if {[dict get $invoice collection_method] ne "charge_automatically"} {
                set invoice [$client invoices update $id -idempotency_key collection_$order \
                    -params {collection_method charge_automatically auto_advance false}]
            }
            if {![llength [dict get $invoice lines data]]} {
                $client invoice_items create -idempotency_key line_$order -params [list customer $customer invoice $id \
                    amount $amount currency $currency description $description discountable false]
            }
            set invoice [$client invoices retrieve $id]
            if {[dict get $invoice total] != $amount || [dict get $invoice currency] ne $currency ||
                [dict get $invoice amount_due] != $amount} {error "Invoice amount does not match the settled purchase"}
            if {[dict get $invoice status] eq "draft"} {
                set invoice [$client invoices finalize $id -idempotency_key finalize_hosted_$order -params {auto_advance false}]
            }
        }
        if {[dict get $invoice status] eq "open" && [dict get $invoice total] == $amount &&
            [dict get $invoice currency] eq $currency && [dict get $invoice amount_remaining] == $amount} {
            set invoice [$client invoices attach_payment $id -idempotency_key attach_$order -params [list payment_intent $pi]]
        }
        if {[dict get $invoice status] ne "paid" || [dict get $invoice amount_paid] != $amount ||
            [dict get $invoice currency] ne $currency} {error "Invoice was not settled for the order amount"}
        set payments [$client invoice_payments list -params [list invoice $id status paid {payment[type]} payment_intent \
            {payment[payment_intent]} $pi limit 1]]
        set payment [lindex [dict get $payments data] 0]
        if {[dict getdef $payment payment payment_intent {}] ne $pi || [dict get $payment amount_paid] != $amount} {
            error "Invoice payment does not match the settled PaymentIntent"
        }
        ::tpersist::db_transaction $db {
            my SaveSummary $client $account invoices $invoice
            my Update wp_orders {invoice_issued 1} "$owned AND invoice_id=:invoice" [dict merge $params [list invoice $id]]
        }
    }
}
