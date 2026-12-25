# Emulate Stripe's durable idempotency and responses without making network calls.
oo::class create TestStripe {
    variable objects calls replay serial amount behaviour hook

    # Seed two customers' data as needed and model active catalog prices.
    constructor {} {
        set objects {}
        set calls {}
        set replay {}
        set serial 0
        set amount 1000
        set behaviour success
        set hook {}
    }

    # Change the price fixture to simulate a stale quote.
    method amount {n} {set amount $n}

    # Choose a failure mode for the next reload submission.
    method behavior {value} {set behaviour $value}

    # Run another worker while the first one holds a job lease.
    method during {command} {set hook $command}

    method call_count {} {llength $calls}

    # Count requests that reached a specific Stripe action.
    method count {resource action} {
        return [llength [lsearch -all -exact $calls [list $resource $action]]]
    }

    # Return a fixture object, including metadata used to sign webhook snapshots.
    method get {resource id} {dict get $objects $resource $id}

    method put {resource object} {dict set objects $resource [dict get $object id] $object}

    method create_params {key} {lindex [dict get $replay $key] 0}

    # Seed an existing customer that predates the application billing package.
    method existing {id} {dict set objects customers $id [dict create id $id livemode 0 metadata {}]}

    # Add a saved card for a known test customer.
    method card {customer id {allow always} {month 2} {year 2032}} {
        dict set objects payment_methods $id [dict create id $id object payment_method type card customer $customer allow_redisplay $allow \
            card [dict create brand visa last4 4242 exp_month $month exp_year $year]]
    }

    # Resolve Stripe resource calls with explicit ownership, repeated creates and recoverable failures.
    method unknown {resource action args} {
        lappend calls [list $resource $action]
        set ids {}
        while {[llength $args] && ![string match -* [lindex $args 0]]} {
            lappend ids [lindex $args 0]
            set args [lrange $args 1 end]
        }
        set params [dict getdef $args -params {}]
        set id [lindex $ids 0]
        if {$resource eq "prices" && $action ne "create"} {
            set credit [dict create id price_credits lookup_key credits-100 product {id prod_credits name {100 credits}} \
                currency usd unit_amount $amount metadata {credits 100} active 1]
            set monthly [dict create id price_monthly lookup_key monthly product {id prod_membership name {Monthly membership}} \
                currency usd unit_amount 2500 recurring {interval month} metadata {subscription_group membership} active 1]
            set annual [dict replace $monthly id price_annual lookup_key annual product {id prod_annual name {Annual membership}} \
                unit_amount 25000 recurring {interval year}]
            if {$action eq "list"} {
                set prices [list $credit $monthly $annual {*}[dict values [dict getdef $objects prices {}]]]
                if {[dict exists $params {lookup_keys[]}]} {
                    set prices [lmap price $prices {
                        if {[dict get $price lookup_key] ne [dict get $params {lookup_keys[]}]} continue
                        set price
                    }]
                }
                return [dict create data $prices has_more 0]
            }
            if {[dict exists $objects prices $id]} {return [dict get $objects prices $id]}
            if {$id eq "price_credits"} {return $credit}
            if {$id eq "price_monthly"} {return $monthly}
            if {$id eq "price_annual"} {return $annual}
            error "unknown price"
        }
        if {$action eq "list"} {
            set data {}
            foreach obj [dict values [dict getdef $objects $resource {}]] {
                switch -- $resource {
                    invoice_payments {
                        if {[dict get $obj payment payment_intent] ne [dict get $params {payment[payment_intent]}]} {continue}
                        if {[dict exists $params invoice] && [dict get $obj invoice] ne [dict get $params invoice]} {continue}
                        if {[dict exists $params {expand[]}]} {dict set obj invoice [my get invoices [dict get $obj invoice]]}
                    }
                    refunds {if {[dict get $obj charge] ne [dict get $params charge]} {continue}}
                    default {if {[dict get $obj customer] ne [dict get $params customer]} {continue}}
                }
                lappend data $obj
            }
            set sorted [lsort -integer -decreasing -index 0 [lmap obj $data {list [dict getdef $obj created 0] $obj}]]
            set data [lmap pair $sorted {lindex $pair 1}]
            if {$behaviour eq "offline"} {return -code error -errorcode {STRIPE TRANSPORT} offline}
            if {$resource eq "subscriptions" && $hook ne {}} {set cmd $hook; set hook {}; {*}$cmd}
            if {[dict exists $params starting_after]} {
                set ids [lmap item $data {dict get $item id}]
                set data [lrange $data [expr {1+[lsearch -exact $ids [dict get $params starting_after]]}] end]
            }
            set limit [dict get $params limit]
            return [dict create has_more [expr {[llength $data] > $limit}] data [lrange $data 0 $limit-1]]
        }
        if {$resource eq "payment_methods" && $action eq "update"} {
            foreach key {exp_month exp_year} {
                dict set objects $resource $id card $key [dict get $params [format {card[%s]} $key]]
            }
            return [dict get $objects $resource $id]
        }
        if {$action eq "retrieve_payment_method"} {
            return [dict get $objects payment_methods [lindex $ids 1]]
        }
        if {$action eq "retrieve"} {return [dict get $objects $resource $id]}
        if {$resource eq "subscription_schedules" && $action in {update release}} {
            set sub [dict get $objects $resource $id subscription]
            if {$action eq "release"} {
                dict set objects subscriptions $sub schedule {}
                dict set objects $resource $id status released
            } else {
                set key [dict get $args -idempotency_key]
                dict set replay $key [list $params $id]
                dict set objects $resource $id metadata web_payments_change [dict get $params {metadata[web_payments_change]}]
                if {$behaviour eq "schedule_update_timeout"} {
                    set behaviour success
                    return -code error -errorcode {STRIPE TRANSPORT} "lost schedule update response"
                }
            }
            return [dict get $objects $resource $id]
        }
        if {$resource eq "subscriptions" && $action eq "update" &&
            [dict exists $params {payment_settings[payment_method_options][card][request_three_d_secure]}]} {
            set order [dict get $objects subscriptions $id metadata web_payments_order]
            if {[dict get $args -idempotency_key] ne "automatic_3ds_$order" ||
                $params ne {{payment_settings[payment_method_options][card][request_three_d_secure]} automatic}} {
                error "Unexpected subscription authentication update"
            }
            if {$behaviour eq "offline"} {return -code error -errorcode {STRIPE TRANSPORT} offline}
            dict set objects subscriptions $id payment_settings payment_method_options card request_three_d_secure automatic
            return [my get subscriptions $id]
        }
        if {$resource eq "subscriptions" && $action eq "update" && [dict exists $params {items[0][id]}]} {
            if {$behaviour eq "decline"} {return -code error -errorcode {STRIPE HTTP 402} declined}
            set item [lindex [dict get $objects subscriptions $id items data] 0]
            if {[dict get $item id] ne [dict get $params {items[0][id]}]} {error "unknown subscription item"}
            set price [my prices retrieve [dict get $params {items[0][price]}]]
            dict set objects subscriptions $id items data [list [dict replace $item price $price quantity [dict get $params {items[0][quantity]}]]]
            dict set objects subscriptions $id metadata web_payments_change [dict get $args -idempotency_key]
            dict set replay [dict get $args -idempotency_key] [list $params $id]
            return [dict get $objects subscriptions $id]
        }
        if {($resource eq "subscriptions" && $action in {update cancel}) || ($resource eq "payment_intents" && $action eq "cancel")} {
            if {$action eq "update"} {dict set objects $resource $id cancel_at_period_end [expr {!![dict get $params cancel_at_period_end]}]} \
            else {dict set objects $resource $id status canceled}
            return [dict get $objects $resource $id]
        }
        if {$resource eq "invoices" && $action eq "update"} {
            if {[dict get $objects invoices $id status] ne "draft" || [dict get $params auto_advance] ne "false"} {
                error "expected a manually managed draft"
            }
            my put invoices [dict merge [my get invoices $id] $params]
            return [my get invoices $id]
        }
        if {$resource eq "invoices" && $action eq "finalize"} {
            set customer [dict get $objects invoices $id customer]
            if {[dict get $objects invoices $id collection_method] eq "send_invoice" && [dict getdef $objects customers $customer email {}] eq {}} {
                error "The customer needs a valid email when collection_method=send_invoice."
            }
            if {[dict get $params auto_advance] ne "false"} {error "unexpected automatic collection"}
            dict set objects invoices $id status open
            dict set objects invoices $id hosted_invoice_url https://invoice.stripe.com/i/acct_fixture/$id
            return [my get invoices $id]
        }
        if {$resource eq "invoices" && $action eq "attach_payment"} {
            set pi [dict get $params payment_intent]
            set invoice [my get invoices $id]
            if {[dict get $invoice status] ne "open"} {error "expected an open invoice"}
            set total [dict get $invoice total]
            my put invoice_payments [dict create id inpay_$pi invoice $id amount_paid $total payment [list type payment_intent payment_intent $pi]]
            my put invoices [dict replace $invoice status paid amount_paid $total amount_remaining 0]
            if {$behaviour eq "attach_timeout"} {
                set behaviour success
                return -code error -errorcode {STRIPE TRANSPORT} "lost attach response"
            }
            return [my get invoices $id]
        }
        if {$action ne "create"} {error "unexpected action $resource $action"}
        set key [dict get $args -idempotency_key]
        if {[dict exists $replay $key]} {
            lassign [dict get $replay $key] previous identifier
            if {$previous ne $params} {error "idempotency key reused with different parameters"}
            return [dict get $objects $resource $identifier]
        }
        set prefix [dict get {customers cus payment_intents pi setup_intents seti subscriptions sub subscription_schedules sched prices price invoices in invoice_items ii} $resource]
        set id [format {%s_test%d} $prefix [incr serial]]
        set object [dict create id $id customer [dict getdef $params customer ""] created [clock seconds]]
        switch -- $resource {
            invoices {
                if {[dict get $params pending_invoice_items_behavior] ne "exclude" ||
                    [dict get $params auto_advance] ne "false" || [dict get $params collection_method] ne "charge_automatically" ||
                    [dict exists $params days_until_due]} {
                    error "unexpected invoice collection settings"
                }
                set object [dict merge $object [dict create object invoice number INV-$id metadata [list web_payments_order [dict get $params {metadata[web_payments_order]}]] \
                    collection_method [dict get $params collection_method] currency [dict get $params currency] status draft lines {data {}} total 0 amount_due 0 amount_remaining 0]]
            }
            invoice_items {
                set invoice [dict get $params invoice]
                set total [dict get $params amount]
                if {[dict get $objects invoices $invoice status] ne "draft"} {error "expected draft invoice"}
                dict set objects invoices $invoice lines data [list $object]
                foreach field {total amount_due amount_remaining} {dict set objects invoices $invoice $field $total}
            }
            prices {
                set object [dict create id $id active true product [dict create id prod_$serial name [dict get $params {product_data[name]}]]]
                foreach attr {lookup_key nickname currency unit_amount} {dict set object $attr [dict get $params $attr]}
                if {[dict exists $params {metadata[subscription_group]}]} {dict set object metadata subscription_group [dict get $params {metadata[subscription_group]}]}
                if {[dict exists $params {recurring[interval]}]} {dict set object recurring interval [dict get $params {recurring[interval]}]}
            }
            payment_intents {
                dict set object livemode 0
                dict set object object payment_intent
                dict set object amount [dict get $params amount]
                dict set object amount_received [dict get $params amount]
                dict set object currency [dict get $params currency]
                dict set object metadata web_payments_order [dict get $params {metadata[web_payments_order]}]
                dict set object status requires_payment_method
                if {[dict exists $params off_session]} {
                    dict set object status [dict getdef {action requires_action decline requires_payment_method} $behaviour succeeded]
                }
                dict set object client_secret secret_$id
            }
            setup_intents {
                dict set object object setup_intent
                dict set object usage [dict get $params usage]
                dict set object status requires_payment_method
                dict set object client_secret secret_$id
            }
            subscription_schedules {
                set sub [dict get $params from_subscription]
                if {[dict getdef $objects subscriptions $sub schedule {}] ne {}} {error "subscription already has schedule"}
                set item [lindex [dict get $objects subscriptions $sub items data] 0]
                set phase [dict create start_date [clock seconds] end_date [dict get $item current_period_end] \
                    items [list [dict create price [dict get $item price id] quantity [dict get $item quantity]]]]
                set object [dict create id $id subscription $sub status active phases [list $phase]]
                dict set objects subscriptions $sub schedule $id
            }
            subscriptions {
                set price [my prices retrieve [dict get $params {items[0][price]}]]
                dict set object items data [list [dict create id si_$serial quantity 1 price $price current_period_end [expr {[clock seconds]+2592000}]]]
                dict set object metadata web_payments_order [dict get $params {metadata[web_payments_order]}]
                if {[dict exists $params {metadata[subscription_group]}]} {dict set object metadata subscription_group [dict get $params {metadata[subscription_group]}]}
                dict set object status incomplete
                dict set object payment_settings payment_method_options card request_three_d_secure \
                    [dict getdef $params {payment_settings[payment_method_options][card][request_three_d_secure]} automatic]
                dict set object latest_invoice confirmation_secret client_secret secret_$id
            }
        }
        dict set replay $key [list $params $id]
        dict set objects $resource $id $object
        if {$resource eq "invoices" && $behaviour eq "invoice_create_timeout"} {
            set behaviour success
            return -code error -errorcode {STRIPE TRANSPORT} "lost invoice create response"
        }
        if {$resource eq "subscription_schedules" && $behaviour eq "schedule_create_timeout"} {
            set behaviour success
            return -code error -errorcode {STRIPE TRANSPORT} "lost schedule create response"
        }
        if {$resource eq "subscriptions" && $behaviour eq "timeout"} {
            set behaviour success
            return -code error -errorcode {STRIPE TRANSPORT} "uncertain response"
        }
        if {$resource eq "payment_intents" && [dict exists $params off_session]} {
            if {$hook ne {}} {set cmd $hook; set hook {}; {*}$cmd}
            if {$behaviour eq "timeout"} {
                set behaviour success
                return -code error -errorcode {STRIPE TRANSPORT} "uncertain response"
            }
            if {$behaviour in {action decline}} {
                return -code error -errorcode {STRIPE HTTP 402 req_fixture} -stripe_error [dict create payment_intent $object] "declined"
            }
        }
        return $object
    }
}

# Replace only the HTTP client on a test service and retain the production business logic.
proc use_fixture {service stripe} {
    # Substitute a provider on this single disposable service instance.
    oo::objdefine $service method test_client {provider} {
        my variable stripe
        $stripe destroy
        set stripe $provider
    }
    $service test_client $stripe
}

# Return the expected Stripe event bytes and genuine v1 signature for an object.
proc delivery {object {eventId evt_test} {eventType payment_intent.succeeded}} {
    set data {}
    foreach k {id object customer currency status} {dict set data $k [list S [dict get $object $k]]}
    foreach k {amount amount_received} {dict set data $k [list N [dict get $object $k]]}
    dict set data metadata [::ttrek::web::payments::strings [dict get $object metadata]]
    return [signed_delivery $data $eventId $eventType]
}

proc signed_delivery {data eventId eventType {created {}} {live 0}} {
    set now [clock seconds]
    if {$created eq {}} {set created $now}
    set event [list M [dict create id [list S $eventId] object {S event} type [list S $eventType] created [list N $created] \
        livemode [list BOOL $live] data [list M [dict create object [list M $data]]]]]
    set bytes [encoding convertto utf-8 [::tjson::typed_to_json $event]]
    set signature [::thashlib::hmac_sha256 -hex whsec_fixture [binary format a*a* "$now." $bytes]]
    return [list $bytes "t=$now,v1=$signature"]
}

# Start a tenant with isolated tables, encrypted storage and a fake Stripe transport.
proc start {{overrides {}} {database :memory:}} {
    global db service stripe keys uid mountConfig
    set db [::tpersist::db_connect -database $database -autobegin 0]
    ::ttrek::web::payments::initdb $db
    set uid [::ttrek::web::payments::new_id user]
    set mountConfig [dict merge [dict create stripe_publishable_key pk_test_fixture \
        catalog_file [file join $::root examples catalog.json] auto_reload_enabled true] $overrides]
    set service [::ttrek::web::payments::prepare_mount -store [dict create -connection $db -tenant shop] \
        -config $mountConfig -secret_config $keys]
    set stripe [TestStripe new]
    use_fixture $service $stripe
}

# Release test resources after one service scenario.
proc stop {} {
    $::service destroy
    ::tpersist::db_disconnect $::db
}

# Return one persisted fixture row selected by a package-generated identifier.
proc stored {table id} {
    set query [::tpersist::db_where [::tpersist::db_select wp_$table] -expr {id=:id}]
    lindex [dict get [::tpersist::db_execute $::db $query -params [dict create id $id]] rows] 0
}

# Enable automatic reload and return its saved customer and the first queued job.
proc opt_in {} {
    global service stripe uid
    set order [$service checkout $uid]
    set step [$service submit $uid [dict get $order id]]
    set setup [$stripe get setup_intents [string range [dict get $step client_secret] 7 end]]
    set customer [dict get $setup customer]
    $stripe card $customer pm_fixture
    set terms [::ttrek::web::payments::quote [dict get [$service catalog] credits-100]]
    $service preferences $uid 1 10 credits-100 pm_fixture [::ttrek::web::payments::quote_tag $terms]
    return [list $customer [::ttrek::web::payments::schedule_reload $service -user_id $uid]]
}

# Inspect persisted rows and simulate an interrupted order in the fixture database.
proc fixture_rows {table columns} {
    dict get [::tpersist::db_execute $::db [::tpersist::db_select $table -expr $columns]] rows
}

proc update_fixture_order {id values args} {
    set query [::tpersist::db_values [::tpersist::db_update wp_orders] $values {*}$args]
    ::tpersist::db_execute $::db [::tpersist::db_where $query -expr {id=:id}] -params [dict create id $id]
}
