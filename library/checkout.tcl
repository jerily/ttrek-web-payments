oo::define ::ttrek::web::payments::Service {
    # Persist a local checkout quote without creating a Stripe intent or subscription.
    method checkout {uid {offerKey {}} {stored false}} {
        set kind setup
        set terms [dict create currency [dict get $config setup_currency] usage [dict get $config stripe_usage]]
        set title "Save a payment method"
        if {$offerKey ne ""} {
            set offer [my Offer $offerKey $stored]
            set terms [::ttrek::web::payments::quote $offer]
            set kind [expr {[dict get $terms interval] eq "" ? "payment" : "subscription"}]
            set title [dict get $offer name]
            if {!$stored && [dict get $offer subscription_group] ne {}} {
                set state [my group_status $uid [dict get $offer subscription_group] true]
                if {[dict get $state state] eq "unavailable"} {
                    ::ttrek::web::payments::fail 503 "Subscription availability could not be verified. Try again shortly."
                }
                if {[dict get $state state] ne "available"} {
                    ::ttrek::web::payments::fail 409 "This plan group is unavailable for a new checkout. Open Billing to manage it."
                }
            }
        }
        return [my NewCheckout $uid $kind $offerKey $title $terms]
    }

    method offer_checkout {uid key} {my checkout $uid $key true}
    method setup_checkout {uid} {my checkout $uid}

    # The application computes the total and freezes its order in the same transaction.
    method order_checkout {uid amount currency {hold_seconds {}}} {
        if {![regexp {^[1-9][0-9]{0,7}$} $amount] || ![regexp {^[a-z]{3}$} $currency]} {
            error "expected a positive minor-unit amount and a lowercase currency"
        }
        set terms [dict create amount $amount currency $currency credits 0]
        if {$hold_seconds ne {}} {
            if {![string is integer -strict $hold_seconds] || $hold_seconds < 1 || $hold_seconds > 82800} {
                ::ttrek::web::payments::fail 422 "Choose a checkout hold of 1 to 82800 seconds."
            }
            dict set terms hold_seconds $hold_seconds
        }
        return [my NewCheckout $uid payment {} "Order payment" $terms]
    }

    method NewCheckout {uid kind offerKey title terms} {
        if {$kind eq "payment" && [dict get $config stripe_usage] eq "off_session"} {
            dict set terms setup_future_usage off_session
        }
        set account [my Account $uid]
        set id [::ttrek::web::payments::new_id checkout]
        set description {}
        if {$kind eq "payment" && [dict get $config stripe_document_link_mode] eq "hosted_invoice"} {set description $title}
        my Insert wp_orders {id :id account :account kind :kind offer :offer checkout_title :title quote :terms invoice_description :description status 'ready' created_at :now} \
            [dict create id $id account [dict get $account id] kind $kind offer $offerKey title $title terms $terms description $description now [clock seconds]]
        return [my CheckoutDetails $id $kind $title $terms]
    }

    method CheckoutDetails {id kind title terms} {
        return [dict create id $id mode [expr {$kind eq "invoice" ? "payment" : $kind}] title $title terms $terms fields $checkoutFields \
            allowed_payment_methods [join [dict get $config allowed_payment_methods]] \
            link_wallet [expr {[dict get $config disable_stripe_link] ? "never" : "auto"}]]
    }

    # Reopen the buyer's frozen quote without consulting Stripe or the current catalog.
    method reserved_order {uid id} {
        set owner [dict get [my Account $uid] id]
        set row [lindex [my Select wp_orders {kind,quote,status,checkout_title,invoice_description} \
            {account=:account AND id=:id AND kind IN ('payment','setup','subscription','invoice')} [dict create account $owner id $id]] 0]
        if {$row eq {}} {::ttrek::web::payments::fail 404 "Checkout not found."}
        if {[dict get $row status] eq "canceled"} {::ttrek::web::payments::fail 409 "This checkout was canceled."}
        set kind [dict get $row kind]
        set terms [dict get $row quote]
        if {[dict get $row status] ne "ready" && $kind eq "subscription" && [dict getdef $terms subscription_group {}] ne {}} {
            if {[my Select wp_subscription_groups id {id=:id AND account=:account} [list id $id account $owner]] eq {}} {
                ::ttrek::web::payments::fail 404 "Pending subscription checkout not found."
            }
        }
        set title [dict getdef $row checkout_title {}]
        if {$title eq {}} {
            set title [dict getdef $row invoice_description {}]
            if {$title eq {}} {
                set title [dict get {setup {Save a payment method} payment {Order payment} subscription {Continue subscription checkout}} $kind]
            }
        }
        return [my CheckoutDetails $id $kind $title $terms]
    }

    # Store the returned Stripe ID without overwriting an earlier successful webhook.
    method BindRemote {order remote} {
        set params [dict create id $order remote $remote]
        ::tpersist::db_transaction $db {
            set result [my Update wp_orders {remote :remote} {id=:id AND (remote IS NULL OR remote=:remote)} \
                $params id]
            if {$result eq {}} {error "Stripe object does not match billing order"}
            my Update wp_orders {status 'waiting'} {id=:id AND status IN ('ready','sending')} \
                [dict create id $order]
        }
    }

    # Return the confirmation step associated with a Stripe intent or subscription.
    method Confirmation {kind object} {
        if {$kind eq "subscription"} {
            if {[dict get $object status] in {canceled incomplete_expired}} {
                ::ttrek::web::payments::fail 409 "This subscription has ended. Open Billing to choose a new plan."
            }
            set pending [dict getdef $object pending_setup_intent {}]
            if {$pending ne {}} {return [my Confirmation setup $pending]}
            set secret [dict getdef $object latest_invoice confirmation_secret client_secret ""]
            if {[dict get $object status] in {active trialing} || $secret eq ""} {
                if {[dict get $object status] ni {active trialing}} {
                    ::ttrek::web::payments::fail 409 "Subscription has no pending confirmation. Review billing."
                }
                return [dict create mode complete]
            }
            return [dict create mode payment client_secret $secret]
        }
        if {[dict get $object status] in {succeeded processing requires_capture}} {return [dict create mode complete]}
        if {[dict get $object status] eq "canceled"} {::ttrek::web::payments::fail 409 "This checkout was canceled."}
        return [dict create mode $kind client_secret [dict get $object client_secret]]
    }

    method SelectedCard {client account kind billingId} {
        if {$billingId eq ""} {return ""}
        if {$kind eq "setup"} {
            ::ttrek::web::payments::fail 400 "Saved-card selection is unavailable for this checkout."
        }
        return [my VerifiedCard $client $account $billingId $kind]
    }

    method VerifiedCard {client account billingId {kind {}}} {
        set cards [my CheckoutCards $account $billingId $kind]
        if {![dict exists $cards $billingId]} {::ttrek::web::payments::fail 404 "Saved card unavailable."}
        set method [dict get $cards $billingId id]
        set customer [dict get $account customer]
        set card [$client customers retrieve_payment_method $customer $method]
        if {[dict get $card id] ne $method || [dict getdef $card customer ""] ne $customer ||
            ![my CardEligible $kind $card]} {
            ::ttrek::web::payments::fail 409 "Saved card unavailable. Choose another payment method."
        }
        return $method
    }

    # Create or recover the authenticated user's intent only when the form is submitted.
    method submit {uid order {billingId original}} {
        my Payment checkout_submit SubmitCheckout $uid $order $billingId
    }

    method SubmitCheckout {client uid order {billingId original}} {
        set account [my Account $uid]
        set params [dict create id $order account [dict get $account id] now [clock seconds]]
        set row [lindex [my Select wp_orders {*} \
            {id=:id AND account=:account AND kind IN ('payment','setup','subscription','invoice')} \
            [dict filter $params key id account]] 0]
        if {$row eq {}} {::ttrek::web::payments::fail 404 "Checkout not found."}
        set kind [dict get $row kind]
        if {$kind eq "invoice"} {return [my InvoiceConfirmation $client $account $row $billingId]}
        set resource [dict get {payment payment_intents setup setup_intents subscription subscriptions} $kind]
        set terms [dict get $row quote]
        set expand {}
        if {$kind eq "subscription"} {
            set expand {{expand[]} latest_invoice.confirmation_secret {expand[]} pending_setup_intent}
        }
        set remote [dict getdef $row remote ""]
        if {[dict get $row status] eq "paid"} {return [dict create mode complete]}
        if {[dict get $row status] eq "canceled"} {::ttrek::web::payments::fail 409 "This checkout was canceled."}
        # A worker replaying a lost create response must use the original parameters.
        set replay [expr {$billingId eq "original" && $remote eq {} && [dict get $row sent_at]}]
        if {$billingId eq "original"} {
            set billingId [expr {$replay ? [dict getdef $terms saved_card {}] : {}}]
        }
        if {$replay && [dict exists $terms saved_method]} {
            set selected [my Unseal [list checkout_method $order] [dict get $terms saved_method]]
        } else {
            set selected [my SelectedCard $client $account $kind $billingId]
        }
        set group [dict getdef $terms subscription_group {}]
        if {$remote eq {}} {
            if {($group eq {} || ![dict get $row sent_at]) && [clock seconds] - [dict get $row created_at] >= 82800} {
                ::ttrek::web::payments::fail 409 "Checkout expired. Review billing before starting another."
            }
            if {[dict get $row offer] ne "" && ![dict get $row sent_at]} {
                my CheckQuote $client [dict get $row offer] [dict remove $terms setup_future_usage]
            }
            set customer [my Customer $client $account]
            if {$group ne {}} {
                set state [my GroupState $client [dict replace $account customer $customer] $group]
                if {[dict get $row sent_at] && [dict get $state claim] eq $order && [dict get $state remote] ne {}} {
                    set remote [dict get $state remote]
                    my BindRemote $order $remote
                }
            }
        }
        if {$remote ne {}} {
            set step [my Confirmation $kind [$client $resource retrieve $remote -params $expand]]
            if {$kind eq "payment" && [dict get $step mode] ne "complete"} {
                set owner [dict get $account id]
                set tag [my Tag payment_intents $remote]
                set item [lindex [my Select wp_billing summary {resource='payment_intents' AND account=:owner AND external_id=:tag} [list owner $owner tag $tag]] 0]
                if {$item ne {}} {
                    set snapshot [my Unseal [list billing $owner payment_intents $tag] [dict get $item summary]]
                    if {[dict exists $snapshot failed_attempt]} {
                        dict set terms previous_failure [dict get $snapshot failed_attempt]
                        my Update wp_orders {quote :terms} {account=:owner AND id=:id} [list terms $terms owner $owner id $order]
                    }
                }
            }
            if {$selected ne ""} {dict set step payment_method $selected}
            return $step
        }
        ::tpersist::db_transaction $db {
            set lifetime [expr {[dict get $row sent_at] ? 82800 : [dict getdef $terms hold_seconds 82800]}]
            if {[clock seconds] - [dict get $row created_at] >= $lifetime} {
                ::ttrek::web::payments::fail 409 "Checkout expired. Review billing before starting another."
            }
            if {$group ne {}} {my ReserveGroup [dict get $account id] $group $order $state}
            if {![dict get $row sent_at]} {
                if {$kind in {payment setup}} {dict set terms allowed_payment_method_types {card}}
                if {[dict get $config request_three_d_secure]} {dict set terms request_three_d_secure true}
                dict set terms saved_card $billingId
                if {$selected ne {}} {dict set terms saved_method [my Seal [list checkout_method $order] $selected]}
                dict set params quote $terms
                my Update wp_orders {sent_at :now status 'sending' quote :quote} {id=:id AND sent_at=0 AND status='ready'} \
                    [dict filter $params key now quote id]
            }
            set claimed [lindex [my Select wp_orders {quote,status} {id=:id} [dict create id $order]] 0]
            if {[dict get $claimed status] eq "canceled"} {::ttrek::web::payments::fail 409 "This checkout was canceled."}
            set terms [dict get $claimed quote]
            if {[dict getdef $terms saved_card ""] ne $billingId} {
                ::ttrek::web::payments::fail 409 "Retry the original payment method to finish the pending submission."
            }
        }
        set fields [list customer $customer {metadata[web_payments_order]} $order]
        foreach type [dict getdef $terms allowed_payment_method_types {}] {
            lappend fields {allowed_payment_method_types[]} $type
        }
        if {[dict getdef $terms request_three_d_secure false]} {
            if {$kind eq "subscription"} {
                lappend fields {payment_settings[payment_method_options][card][request_three_d_secure]} challenge
            } else {
                lappend fields {payment_method_options[card][request_three_d_secure]} challenge
            }
        }
        switch -- $kind {
            payment {
                if {$selected ne ""} {lappend fields payment_method $selected}
                if {[dict exists $terms setup_future_usage]} {lappend fields setup_future_usage [dict get $terms setup_future_usage]}
                lappend fields amount [dict get $terms amount] currency [dict get $terms currency]
            }
            setup {lappend fields usage [dict getdef $terms usage off_session]}
            subscription {
                if {$group ne {}} {lappend fields {metadata[subscription_group]} $group}
                if {$selected ne ""} {lappend fields default_payment_method $selected}
                lappend fields {items[0][price]} [dict get $terms id] currency [dict get $terms currency] payment_behavior default_incomplete \
                    {payment_settings[payment_method_types][]} card \
                    {payment_settings[save_default_payment_method]} on_subscription {*}$expand
            }
        }
        try {
            set object [$client $resource create -params $fields -idempotency_key $order]
        } trap {STRIPE HTTP 400} {message options} {
            if {$group ne {} && [dict getdef $options -stripe_error type {}] eq "invalid_request_error"} {
                ::tpersist::db_transaction $db {
                    if {[my Update wp_orders {status 'canceled'} {id=:id AND remote IS NULL} [dict create id $order] id] ne {}} {
                        my ReleaseGroup $order
                    }
                }
            }
            return -options $options $message
        }
        my BindRemote $order [dict get $object id]
        set step [my Confirmation $kind $object]
        if {$selected ne ""} {dict set step payment_method $selected}
        return $step
    }

    # Close an unused order locally or reconcile its existing payment intent.
    method close_checkout {uid order} {
        set account [my Account $uid]
        set params [dict create id $order account [dict get $account id]]
        set owned {id=:id AND account=:account AND kind='payment' AND offer=''}
        if {[my Update wp_orders {status 'canceled'} "$owned AND status='ready' AND sent_at=0 AND remote IS NULL" $params id] ne {}} {
            return canceled
        }
        set row [lindex [my Select wp_orders {id,sent_at,created_at,quote} $owned $params] 0]
        if {$row eq {}} {::ttrek::web::payments::fail 404 "Checkout not found."}
        # A submission may already have reached the provider before its ID was saved.
        set status [my payment_status $uid $order true]
        if {$status eq "unbound" && [dict exists $row quote hold_seconds] && [dict get $row sent_at] &&
            [clock seconds]-[dict get $row created_at] < 82800} {
            # Replay only an already claimed submission, with its frozen parameters and idempotency key.
            my submit $uid $order
            set status [my payment_status $uid $order true]
        }
        if {$status eq "unbound"} {return processing}
        return $status
    }

    # Browser and storefront status reads use only the buyer's verified local records.
    method payment_status {uid order {cancel false}} {
        if {$cancel} {return [my CancelPayment $uid $order]}
        set account [my Account $uid]
        set owner [dict get $account id]
        set row [lindex [my Select wp_orders {kind,status,remote,quote} {account=:owner AND id=:id} [list owner $owner id $order]] 0]
        if {$row eq {}} {::ttrek::web::payments::fail 404 "Payment not found."}
        if {[dict get $row kind] eq "invoice"} {return [my InvoiceStatus $account $row]}
        switch -- [dict get $row status] {
            paid - complete {return succeeded}
            canceled - failed {return [dict get $row status]}
            ready {return unbound}
        }
        set remote [dict getdef $row remote {}]
        if {$remote eq {}} {return unbound}
        set kind [dict get $row kind]
        if {$kind eq "setup"} {return processing}
        set resource [expr {$kind eq "subscription" ? "subscriptions" : "payment_intents"}]
        set tag [my Tag $resource $remote]
        set item [lindex [my Select wp_billing summary {account=:owner AND resource=:resource AND external_id=:tag} \
            [list owner $owner resource $resource tag $tag]] 0]
        if {$item ne {}} {
            set summary [my Unseal [list billing $owner $resource $tag] [dict get $item summary]]
            switch -- [dict get $summary status] {
                active - trialing {return succeeded}
                canceled - incomplete_expired {return canceled}
                unpaid - past_due {return failed}
            }
            if {[dict exists $summary failed_attempt] && [dict get $summary failed_attempt] ne [dict getdef $row quote previous_failure {}]} {return failed}
        }
        return processing
    }

    # Explicit cancellation resolves any in-flight confirmation before releasing stock.
    method CancelPayment {uid order} {
        my Payment close_checkout CancelPaymentIntent $uid $order
    }

    method CancelPaymentIntent {client uid order} {
        set account [my Account $uid]
        set params [dict create id $order account [dict get $account id]]
        set row [lindex [my Select wp_orders {*} {account=:account AND id=:id AND kind='payment'} $params] 0]
        if {$row eq {}} {::ttrek::web::payments::fail 404 "Payment not found."}
        if {[dict get $row status] eq "paid"} {
            return [my SettledStatus $client $account $row]
        }
        if {[dict get $row status] eq "canceled"} {return canceled}
        set remote [dict getdef $row remote ""]
        if {$remote eq ""} {return unbound}
        set terms [dict get $row quote]
        set options {}
        if {[dict exists $terms setup_future_usage]} {set options [list -params {{expand[]} payment_method}]}
        set intent [$client payment_intents retrieve $remote {*}$options]
        if {[dict get $intent id] ne $remote || [dict get $intent customer] ne [dict get $account customer] ||
            [dict get $intent livemode] != $live || [dict getdef $intent metadata web_payments_order ""] ne $order ||
            [dict get $intent amount] != [dict get $terms amount] || [dict get $intent currency] ne [dict get $terms currency]} {
            ::ttrek::web::payments::fail 409 "Stripe payment does not match this checkout."
        }
        if {[dict get $intent status] in {requires_payment_method requires_confirmation requires_action requires_capture}} {
            try {
                set intent [$client payment_intents cancel $remote -idempotency_key cancel_$order]
            } trap {STRIPE HTTP 400} {message options} {
                # Confirmation can win between retrieval and cancellation.
                set status [my payment_status $uid $order]
                if {$status in {succeeded canceled}} {return $status}
                return processing
            }
        }
        if {[dict get $intent status] eq "succeeded"} {
            ::tpersist::db_transaction $db {
                my Credit $row $intent $uid
                if {[dict exists $terms setup_future_usage]} {my SyncIntentCard $client $account [dict get $account customer] $intent true}
            }
            return [my SettledStatus $client $account $row]
        }
        return [dict get $intent status]
    }

    # A document delivery failure must not make a settled storefront order appear unpaid.
    method SettledStatus {client account order} {
        if {[dict getdef $order invoice_description {}] ne {} && ![dict get $order invoice_issued]} {
            set id [dict get $order id]
            try {
                my IssueInvoice $client $account $id [dict get $order remote] [dict get $account customer]
            } on error {message options} {
                puts stderr "ttrek-web-payments: invoice pending for $id ([dict get $options -errorcode])"
            }
        }
        return succeeded
    }

    method cancel_subscription {uid subscription mode} {
        dict filter [my cancel $uid $subscription $mode] key status cancel_at_period_end
    }

    # Apply only an enabled cancellation mode to a subscription owned by this customer.
    method cancel {uid subscription mode} {
        my Payment cancel_subscription CancelSubscription $uid $subscription $mode
    }

    method CancelSubscription {client uid subscription mode} {
        set permission [expr {$mode eq "keep" ? "period_end" : $mode}]
        if {$permission ni [dict get $config cancellation_modes]} {::ttrek::web::payments::fail 403 "Cancellation mode unavailable."}
        set account [my Account $uid]
        set customer [dict getdef $account customer ""]
        if {$customer eq ""} {::ttrek::web::payments::fail 404 "Subscription not found."}
        set item [$client subscriptions retrieve $subscription]
        if {[dict get $item customer] ne $customer} {::ttrek::web::payments::fail 404 "Subscription not found."}
        if {$mode eq "keep"} {
            set end [::ttrek::web::payments::subscription_end $item]
            if {[dict get $item status] in {canceled incomplete_expired} ||
                ([dict getdef $item cancel_at_period_end 0] && ($end eq {} || $end <= [clock seconds]))} {
                ::ttrek::web::payments::fail 409 "This subscription has ended. Open Billing to choose a new plan."
            }
            if {[dict getdef $item cancel_at_period_end 0]} {
                try {
                    set item [$client subscriptions update $subscription -params {cancel_at_period_end false}]
                } trap {STRIPE HTTP 400} {message options} {
                    set current [$client subscriptions retrieve $subscription]
                    if {[dict get $current status] in {canceled incomplete_expired}} {
                        ::ttrek::web::payments::fail 409 "This subscription has ended. Open Billing to choose a new plan."
                    }
                    return -options $options $message
                }
            }
        } elseif {[dict get $item status] ne "canceled"} {
            set change [my ChangeForCancel $client $item]
            if {$change ne {}} {my ReleaseSchedule $client [dict get $item schedule] $change}
            if {$mode eq "immediate"} {
                set item [$client subscriptions cancel $subscription]
            } elseif {![dict getdef $item cancel_at_period_end 0]} {
                set item [$client subscriptions update $subscription -params {cancel_at_period_end true}]
            }
        }
        my SaveSummary $client $account subscriptions $item
        return $item
    }
}
