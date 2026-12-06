# Identify the exact terms displayed alongside an automatic reload offer.
proc ::ttrek::web::payments::quote_tag {terms} {
    ::thashlib::sha256 -hex [encoding convertto utf-8 $terms]
}

oo::define ::ttrek::web::payments::Service {
    method reload_preferences {uid enabled {minimum {}} {pack {}} {card {}} {consent {}}} {
        if {$enabled eq "0"} {return [my preferences $uid 0]}
        if {$enabled ne "1" || $consent ne "yes"} {::ttrek::web::payments::fail 400 "Consent is required for off-session reloads."}
        lassign [split $pack ~] key tag
        my preferences $uid 1 $minimum $key $card $tag
    }

    # Record new off-session consent or revoke an existing agreement.
    method preferences {uid enabled {minimum {}} {key {}} {method {}} {tag {}}} {
        my Payment reload_preferences SetReloadPreferences $uid $enabled $minimum $key $method $tag
    }

    method SetReloadPreferences {client uid enabled {minimum {}} {key {}} {method {}} {tag {}}} {
        if {![string is boolean -strict $enabled]} {::ttrek::web::payments::fail 400 "Invalid reload setting."}
        set account [my Account $uid]
        set params [dict create account [dict get $account id] now [clock seconds]]
        if {$enabled} {
            if {![dict get $config auto_reload_enabled]} {::ttrek::web::payments::fail 403 "Automatic reloads are disabled."}
            if {![regexp {^[1-9][0-9]{0,8}$} $minimum]} {::ttrek::web::payments::fail 400 "Choose a positive credit threshold."}
            set offer [my Offer $key]
            set terms [::ttrek::web::payments::quote $offer]
            if {[dict get $terms interval] ne "" || ![dict get $terms credits] ||
                [::ttrek::web::payments::quote_tag $terms] ne $tag} {::ttrek::web::payments::fail 409 "Review the current credit pack."}
            my CheckQuote $client $key $terms
            set customer [dict getdef $account customer ""]
            if {$customer eq ""} {::ttrek::web::payments::fail 400 "Save a payment method first."}
            if {[string match bill_* $method]} {
                set method [my VerifiedCard $client $account $method]
            } else {
                set pm [$client customers retrieve_payment_method $customer $method]
                if {[dict get $pm customer] ne $customer || [dict get $pm type] ne "card"} {
                    ::ttrek::web::payments::fail 400 "Select a saved card for this customer."
                }
            }
            set params [dict merge $params [dict create id [::ttrek::web::payments::new_id consent] terms $terms \
                minimum $minimum key $key]]
            dict set params method [my Seal [list reload-method [dict get $account id] [dict get $params id]] $method]
        }
        ::tpersist::db_transaction $db {
            my Update wp_accounts {enabled 0} {id=:account} [dict filter $params key account]
            my Update wp_consents {revoked_at :now} {account=:account AND revoked_at IS NULL} \
                [dict filter $params key now account]
            if {$enabled} {
                my Insert wp_consents {id :id account :account method :method offer :key quote :terms minimum :minimum accepted_at :now} $params
                my Update wp_accounts {enabled 1 armed 1 minimum :minimum offer :key consent :id notice ''} \
                    {id=:account} \
                    [dict filter $params key minimum key id account]
            }
        }
    }

    # Resolve trusted scheduler arguments within this mount's tenant.
    method Target {args} {
        if {[llength $args] != 2} {error "supply -user_id or -customer_id with its ID"}
        lassign $args key value
        set col [dict get {-user_id uid -customer_id customer_tag} $key]
        if {$value eq ""} {error "empty scheduler target"}
        if {$key eq "-customer_id"} {set value [my Tag customer $value]}
        return [lindex [my Select wp_accounts {*} "$col=:value" [dict create value $value]] 0]
    }

    # Reserve one reload for an opted-in account below its threshold.
    method schedule {args} {
        if {![dict get $config auto_reload_enabled]} {return {}}
        set account [my Target {*}$args]
        if {$account eq {}} {return {}}
        set params [dict create account [dict get $account id] job [::ttrek::web::payments::new_id reload] now [clock seconds]]
        ::tpersist::db_transaction $db {
            set rows [my Update wp_accounts {reload_id :job} \
                {id=:account AND enabled=1 AND armed=1 AND reload_id='' AND balance<minimum} \
                [dict filter $params key job account] {consent} account]
            if {$rows eq {}} {return {}}
            dict set params consent [dict get [lindex $rows 0] consent]
            set consent [lindex [my Select wp_consents {offer,quote,method} {account=:account AND id=:consent} \
                [dict filter $params key account consent]] 0]
            set description {}
            if {[dict get $config stripe_document_link_mode] eq "hosted_invoice"} {
                set description "Automatic reload · [dict get $consent quote credits] credits"
            }
            dict set params description $description
            my Insert wp_orders {invoice_description :description id :job account :account kind 'reload' offer :offer quote :quote method :method
                consent :consent status 'queued' created_at :now} [dict merge $params $consent]
        }
        return [dict get $params job]
    }

    # Scan a bounded batch without scheduling two reloads for one low-balance episode.
    method schedule_many {{limit 100}} {
        ::ttrek::web::payments::batch_limit $limit
        if {![dict get $config auto_reload_enabled]} {return {}}
        set jobs {}
        foreach row [my Select wp_accounts {uid} \
            {enabled=1 AND armed=1 AND reload_id='' AND balance<minimum} {} {id} $limit] {
            set id [my schedule -user_id [dict get $row uid]]
            if {$id ne ""} {lappend jobs $id}
        }
        return $jobs
    }

    # Transition a job once and release or hold the account's pending payment.
    method EndReload {job status notice {claim {}}} {
        set params [dict create id $job status $status notice $notice claim $claim]
        ::tpersist::db_transaction $db {
            set row [lindex [my Update wp_orders {status :status claim '' lease_until 0} \
                {id=:id AND status NOT IN ('paid','skipped') AND (:claim='' OR claim=:claim)} \
                [dict filter $params key status id claim] {account,consent}] 0]
            if {$row eq {}} {return}
            set params [dict merge $params $row]
            dict set params hold [expr {$status in {review action_required} ? $job : ""}]
            if {$status ne "skipped"} {
                my Update wp_accounts {enabled 0} {id=:account AND reload_id=:id AND consent=:consent} \
                    [dict filter $params key account id consent]
            }
            my Update wp_accounts {reload_id :hold notice :notice} {id=:account AND reload_id=:id} \
                [dict filter $params key hold notice account id]
        }
    }

    # Recheck eligibility and ownership of the lease immediately before contacting Stripe.
    method AuthorizeReload {row params} {
        set job [dict get $params id]
        set claim [dict get $params claim]
        ::tpersist::db_transaction $db {
            set account [lindex [my Update wp_accounts {reload_id :id} \
                {id=:account AND enabled=1 AND consent=:consent AND reload_id=:id AND balance<minimum} \
                [dict filter $params key id account consent] {customer} account] 0]
            if {$account eq {} || ![dict get $config auto_reload_enabled]} {
                if {[dict get $row sent_at]} {
                    my EndReload $job review "An earlier charge needs reconciliation." $claim
                } else {my EndReload $job skipped "" $claim}
                return {}
            }
            if {[dict get $row sent_at] && [dict get $params now]-[dict get $row sent_at]>=82800} {
                my EndReload $job review "An earlier charge needs reconciliation." $claim
                return {}
            }
            set marked [my Update wp_orders {sent_at :sent} {id=:id AND claim=:claim AND status='working'} \
                [dict create id $job claim $claim sent [expr {[dict get $row sent_at] ? [dict get $row sent_at] : [dict get $params now]}]] id]
            if {$marked eq {}} {return {}}
        }
        return [my Unseal [list customer [dict get $params account]] [dict get $account customer]]
    }

    # Process one leased job with the same idempotency key after an uncertain response.
    method ProcessOne {client job} {
        set now [clock seconds]
        set claim [::ttrek::web::payments::new_id claim]
        set params [dict create id $job claim $claim now $now expiry [expr {$now+120}]]
        set row [lindex [my Update wp_orders {status 'working' claim :claim lease_until :expiry} \
            {id=:id AND kind='reload' AND status IN ('queued','working') AND lease_until<=:now} \
            [dict filter $params key claim expiry id now] {*}] 0]
        if {$row eq {}} {return}
        set terms [dict get $row quote]
        dict set params account [dict get $row account]
        dict set params consent [dict get $row consent]
        try {
            if {![dict get $row sent_at]} {my CheckQuote $client [dict get $row offer] $terms}
            set customer [my AuthorizeReload $row $params]
            if {$customer eq ""} {return}
            set pi [$client payment_intents create -idempotency_key $job -params [list customer $customer \
                amount [dict get $terms amount] currency [dict get $terms currency] payment_method [my Unseal [list reload-method [dict get $row account] [dict get $row consent]] [dict get $row method]] \
                off_session true confirm true {metadata[web_payments_order]} $job]]
            my ReloadResponse $row $pi $claim
        } trap {WEB PAYMENTS} {message opts} {
            my EndReload $job failed $message $claim
        } trap {STRIPE HTTP} {message opts} {
            set status [lindex [dict get $opts -errorcode] 2]
            set pi [dict getdef $opts -stripe_error payment_intent {}]
            if {$pi ne {} && [dict exists $pi id]} {
                my ReloadResponse $row $pi $claim
            } elseif {$status in {400 402 403 404}} {
                my EndReload $job failed "Reload unavailable. Review the pack and saved card." $claim
            } else {return -options $opts $message}
        }
    }

    # Save an off-session result while allowing an earlier webhook to win.
    method ReloadResponse {row pi {claim {}}} {
        set job [dict get $row id]
        my BindRemote $job [dict get $pi id]
        switch -- [dict get $pi status] {
            requires_action {
                my EndReload $job action_required "Your bank requires confirmation. Confirm the pending reload." $claim
            }
            requires_payment_method - canceled {
                my EndReload $job failed "Reload failed. Review the saved card and enable reloads again." $claim
            }
            default {
                my Update wp_orders {status 'waiting' claim '' lease_until 0} \
                    {id=:id AND status='working' AND claim=:claim} \
                    [dict create id $job claim $claim]
            }
        }
    }

    # Run due jobs either in a bounded batch or for a single account.
    method process {args} {
        my Payment process_reloads ProcessReloads {*}$args
    }

    method ProcessReloads {client args} {
        set options [::ttrek::web::core::options {-limit 100 -user_id {} -customer_id {}} {*}$args]
        set limit [dict get $options -limit]
        ::ttrek::web::payments::batch_limit $limit
        set filter ""
        set params [dict create now [clock seconds]]
        foreach key {-user_id -customer_id} {
            if {[dict get $options $key] eq ""} {continue}
            if {$filter ne ""} {error "choose a single target"}
            set account [my Target $key [dict get $options $key]]
            if {$account eq {}} {return {}}
            dict set params account [dict get $account id]
            set filter { AND account=:account}
        }
        set result {}
        foreach item [my Select wp_orders {id} "kind='reload' AND status IN ('queued','working') AND lease_until<=:now $filter" \
            $params {created_at,id} $limit] {
            set id [dict get $item id]
            try {
                my ProcessOne $client $id
            } trap {STRIPE} {} {
                # Leave the lease in place to bound retries after transient Stripe failures.
                dict set result $id retry
                continue
            }
            dict set result $id [dict get [lindex [my Select wp_orders {status} {id=:id} $item] 0] status]
        }
        return $result
    }
}

# Restrict each scheduler invocation to a bounded amount of work.
proc ::ttrek::web::payments::batch_limit {limit} {
    if {![string is integer -strict $limit] || $limit < 1 || $limit > 1000} {error "batch limit must be 1 through 1000"}
}

# Enqueue one eligible reload by -user_id or -customer_id.
proc ::ttrek::web::payments::schedule_reload {service args} {$service schedule {*}$args}

# Enqueue a bounded batch of eligible reloads across this tenant.
proc ::ttrek::web::payments::schedule_reloads {service {limit 100}} {$service schedule_many $limit}

# Process due reloads with optional -limit, -user_id or -customer_id.
proc ::ttrek::web::payments::process_reloads {service args} {$service process {*}$args}
