package require Tcl 9.1
package require stripe-sdk-tcl-core 0.1.3
package require stripe-sdk-tcl-subscriptions 0.1.0
package require tink 20240704.0.3
package require ksuid 1.0.5
package require ttrek-web-i18n 0.2.0
package require tpersist 0.1.12
package require ttrek-web-components 0.1.12
package require ttrek-web-core 0.3.3
package require ttrek-web-core::support-ids 0.3.1
package require topenapi 0.2
package require ttrek-web-user 3.0.4
package require jinja2 0.2
package require -exact ttrek-web-payments::manifest 0.2.6

namespace eval ::ttrek::web::payments {
    variable root [file dirname [file dirname [info script]]]
    variable field_names {name email phone line1 line2 city state postal_code country}
}

# Generate an application-owned identifier with a domain prefix and a KSUID.
proc ::ttrek::web::payments::new_id {prefix} {
    if {![regexp {^[a-z][a-z0-9]*$} $prefix]} {error "invalid ID prefix"}
    return [format {%s_%s} $prefix [::ksuid::generate_ksuid]]
}

# Return an expected application error suitable for display to a customer.
proc ::ttrek::web::payments::fail {status message} {
    return -code error -errorcode [list WEB PAYMENTS $status] $message
}

# Create the billing tables on a host-owned tpersist connection during deployment.
proc ::ttrek::web::payments::initdb {connection} {
    variable root
    ::ttrek::web::support_ids::initdb $connection
    ::tpersist::db_apply_schema $connection [file join $root sql schema.json] -additive true
}

# Validate a checkout profile and return the billing fields in display order.
proc ::ttrek::web::payments::checkout_fields {config} {
    variable field_names
    switch -- [dict get $config checkout_fields] {
        minimal {set fields {postal_code}}
        full    {set fields {name line1 line2 city state postal_code country}}
        custom  {set fields [dict get $config custom_fields]}
        default {error "checkout_fields must be minimal, full or custom"}
    }
    foreach field $fields {
        if {$field ni $field_names} {error "unknown checkout field: $field"}
    }
    if {[llength [lsort -unique $fields]] != [llength $fields]} {error "duplicate checkout field"}
    return $fields
}

# Both keys belong to this instance. Environment defaults belong to the launcher.
proc ::ttrek::web::payments::stripe_keys {publishable secret} {
    if {![regexp {^pk_(live|test)_.+$} $publishable -> mode] ||
        ![regexp {^(?:sk|rk)_(live|test)_.+$} $secret -> secretMode] || $mode ne $secretMode} {
        error "Configure matching Stripe publishable and secret keys."
    }
    return [dict create stripe_publishable_key $publishable stripe_secret_key $secret mode $mode]
}

package require ttrek-web-payments::handler 1.7

oo::class create ::ttrek::web::payments::Service {
    variable templates db tableSchema tenant users config stripe webhookSecret webhookHandler paymentSettled webhookSettled fileOffers checkoutFields operations live prefix aead mac ownedKeys

    # Bind one tenant's borrowed database, immutable settings and private Stripe client.
    constructor {args} {
        set operations [::ttrek::web::core::read_operations [file join $::ttrek::web::payments::root api operations.json] {}]
        set options [::ttrek::web::core::options {-table_schema {} -store {} -user {} -prefix {} -config {} -secret_config {} -webhook_handler {payments record_event} -payment_settled {} -webhook_settled {}} {*}$args]
        set secrets [::ttrek::web::core::mount_secrets ttrek-web-payments $options]
        set webhookHandler [dict get $options -webhook_handler]
        set paymentSettled [dict get $options -payment_settled]
        set webhookSettled [dict get $options -webhook_settled]
        set store [dict get $options -store]
        set db [dict get $store -connection]
        set tableSchema [dict get $options -table_schema]
        set tenant [dict get $store -tenant]
        if {$tenant eq ""} {error "a tenant is required"}
        set users [dict get $options -user]
        if {$users ne "" && [dict get $users -store -tenant] ne $tenant} {error "user and billing tenants must match"}
        set settings [dict get $options -config]
        set config [::ttrek::web::core::options {
            prefix /billing stripe_publishable_key {} catalog_file {} cancellation_modes period_end subscription_switch_mode immediate
            stripe_document_link_mode hosted_invoice billing_history_layout hidden billing_show_plans true auto_reload_enabled false checkout_fields minimal custom_fields {} setup_currency usd
            disable_stripe_link true stripe_usage off_session request_three_d_secure false
            allowed_payment_methods {card google_pay apple_pay}
            master_template {} templates {} template_renderer {} validate_templates true layout_context {}
            title Billing properties {} assets_url {} billing_addresses {}
        } {*}$settings]
        if {[dict exists $settings custom_fields] && ![dict exists $settings checkout_fields]} {
            dict set config checkout_fields custom
        }
        if {[dict exists $settings custom_fields] && [dict get $config checkout_fields] ne "custom"} {
            error "use checkout_fields custom with custom_fields"
        }
        set checkoutFields [::ttrek::web::payments::checkout_fields $config]
        set prefix [dict get $options -prefix]
        if {$prefix eq ""} {set prefix [dict get $config prefix]}
        set prefix [::ttrek::web::core::normalize_prefix $prefix false]
        if {[dict get $config template_renderer] eq {}} {
            set templates [::ttrek::web::payments::prepare_templates $config]
        }
        foreach option {auto_reload_enabled billing_show_plans disable_stripe_link request_three_d_secure} {
            if {![string is boolean -strict [dict get $config $option]]} {error "invalid $option"}
        }
        if {[dict get $config stripe_document_link_mode] ni {hosted_invoice receipt off}} {
            error "stripe_document_link_mode must be hosted_invoice, receipt, or off"
        }
        if {![dict exists $settings billing_history_layout] && [dict get $config stripe_document_link_mode] ne "hosted_invoice"} {
            dict set config billing_history_layout separate
        }
        if {[dict get $config billing_history_layout] ni {hidden separate invoices_only}} {
            error "billing_history_layout must be hidden, separate or invoices_only"
        }
        if {![regexp {^[a-z]{3}$} [dict get $config setup_currency]]} {error "invalid setup_currency"}
        set methods [dict get $config allowed_payment_methods]
        if {"card" ni $methods} {error "allowed_payment_methods requires card for the card Payment Element"}
        foreach method $methods {
            if {$method ni {card google_pay apple_pay}} {error "unknown checkout payment method: $method"}
        }
        if {[dict get $config stripe_usage] ni {off_session on_session}} {
            error "stripe_usage must be off_session or on_session"
        }
        if {[dict get $config subscription_switch_mode] ni {immediate next_renewal disabled}} {
            error "subscription_switch_mode must be immediate, next_renewal, or disabled"
        }
        foreach mode [dict get $config cancellation_modes] {
            if {$mode ni {immediate period_end}} {error "unknown cancellation mode: $mode"}
        }
        set keys [::ttrek::web::payments::stripe_keys [dict get $config stripe_publishable_key] [dict get $secrets stripe_secret_key]]
        dict set config stripe_publishable_key [dict get $keys stripe_publishable_key]
        set secret [dict get $keys stripe_secret_key]
        set keyMode [dict get $keys mode]
        set webhookSecret [dict get $secrets stripe_webhook_secret]
        set live [expr {$keyMode eq "live"}]
        set tenant [list $tenant $keyMode]
        set ownedKeys {}
        foreach key {aead mac} {
            if {[dict get $secrets ${key}_keyset] ne ""} {
                set handle [::tink::register_keyset [dict get $secrets ${key}_keyset]]
                lappend ownedKeys $handle
            } elseif {[dict exists $store -$key]} {
                set handle [dict get $store -$key]
            } else {error "supply ${key}_keyset in -secret_config or borrow the ttrek-web-user store"}
            set $key $handle
        }
        set fileOffers {}
        if {[dict get $config catalog_file] ne ""} {
            set fileOffers [my StoreCatalog [::ttrek::web::payments::read_catalog [dict get $config catalog_file]]]
        }
        set stripe [::stripe::subscriptions::Client new -api_key $secret]
    }

    # Bind the authorized operation and arguments in the parent. The child receives only payments.
    method Payment {operation implementation args} {
        set child [interp create -safe]
        try {
            set backend [namespace code [list my $implementation $stripe {*}$args]]
            interp alias $child payments {} ::ttrek::web::payments::safe_interp_payments $prefix {expr true} \
                [dict create bound_operation $operation] $backend
            $child eval [list payments $operation]
        } finally {interp delete $child}
    }

    # Release the HTTP session when its host tears down the mount.
    destructor {
        if {[info exists stripe]} {$stripe destroy}
        if {[info exists ownedKeys]} {foreach handle $ownedKeys {::tink::unregister_keyset $handle}}
    }

    # All billing reads and mutations are scoped to the tenant and Stripe mode.
    method Scoped {statement predicate} {
        set statement [::tpersist::db_where $statement [::tpersist::db_eq [::tpersist::db_col tenant] [::tpersist::db_value $tenant]]]
        if {$predicate ne ""} {set statement [::tpersist::db_where $statement -expr $predicate]}
        return $statement
    }

    method Table {name} {
        if {$tableSchema eq ""} {return $name}
        return [::tpersist::db_table $name -schema $tableSchema]
    }

    method Select {table columns predicate {params {}} {sort {}} {limit {}}} {
        set query [my Scoped [::tpersist::db_select [my Table $table] -expr $columns] $predicate]
        if {$sort ne ""} {set query [::tpersist::db_order_by $query -expr $sort]}
        if {$limit ne ""} {set query [::tpersist::db_limit $query $limit]}
        dict get [::tpersist::db_execute $db $query -params $params] rows
    }

    method Write {statement assignments params} {
        set values {}
        dict for {column expression} $assignments {
            dict set values $column [::tpersist::db_expr $expression]
        }
        set statement [::tpersist::db_values $statement $values -expressions]
        dict get [::tpersist::db_execute $db $statement -params $params] rowcount
    }

    method Update {table assignments predicate params {returning {}} {idParam id}} {
        set statement [my Scoped [::tpersist::db_update [my Table $table]] $predicate]
        if {$returning eq ""} {
            my Write $statement $assignments $params
            return {}
        }

        # A matching retry can set the same values a second time. Advancing the
        # revision makes rowcount reliable even on drivers counting changed rows.
        set id [dict get $params $idParam]
        dict set assignments revision revision+1
        ::tpersist::db_transaction $db {
            set count [my Write $statement $assignments $params]
            if {$count == 0} {return {}}
            if {$count != 1} {error "Expected a single billing record"}
            if {$returning eq "id"} {return [list [dict create id $id]]}
            my Select $table $returning {id=:id} [dict create id $id]
        }
    }

    method Insert {table assignments params {conflict {}}} {
        set statement [::tpersist::db_insert [my Table $table]]
        dict set assignments tenant :tenant
        dict set params tenant $tenant
        if {$conflict eq "" || [::tpersist::db_dialect $db] ne "mysql"} {
            if {$conflict ne ""} {set statement [::tpersist::db_on_conflict $statement $conflict {}]}
            return [my Write $statement $assignments $params]
        }
        ::tpersist::db_transaction $db {
            try {
                my Write $statement $assignments $params
            } trap {TDBC CONSTRAINT_VIOLATION 23000 MYSQL 1062} {message options} {
                # Only the declared business key makes an insert idempotent.
                # A collision on another key or outside our snapshot propagates.
                set select [::tpersist::db_select [my Table $table] -columns id]
                foreach col $conflict {
                    set value [::tpersist::db_expr [dict get $assignments $col]]
                    set select [::tpersist::db_where $select [::tpersist::db_eq [::tpersist::db_col $col] $value]]
                }
                set required [dict get [::tpersist::db_compile $select -dialect mysql] required]
                set result [::tpersist::db_execute $db $select -params [dict filter $params key {*}$required]]
                if {[llength [dict get $result rows]]} {return 0}
                return -options $options $message
            }
        }
    }

    # A storefront with its own checkout can mount the authenticated history page.
    method install_history {router} {
        if {$users eq ""} {error "-user is required for a billing page"}
        ::ttrek::web::core::install_component_routes $router
        foreach path [list $prefix $prefix/] {
            $router add GET $path [list ::ttrek::web::payments::dispatch [self] billing_history] -strict true
        }
        $router add POST $prefix/webhook [list ::ttrek::web::payments::dispatch [self] webhook] -strict true
        $router add GET $prefix/processing/:id [list ::ttrek::web::payments::dispatch [self] processing] -strict true
        $router add POST $prefix/pay-invoice [list ::ttrek::web::payments::dispatch [self] pay_invoice] -strict true
        $router add GET $prefix/orders/:id [list ::ttrek::web::payments::dispatch [self] order] -strict true
        $router add POST $prefix/submit [list ::ttrek::web::payments::dispatch [self] submit] -strict true
        $router add GET $prefix/return [list ::ttrek::web::payments::dispatch [self] return] -strict true
        $router add POST $prefix/document [list ::ttrek::web::payments::dispatch [self] document] -strict true
        $router add GET $prefix/assets/:file [list ::ttrek::web::payments::dispatch [self] asset] -strict true
    }

    # Attach the package's routes to the host router.
    method install {router} {
        if {$users eq ""} {error "-user is required for a web mount"}
        if {[string trim $webhookSecret] eq ""} {error "stripe_webhook_secret is required for the billing web mount"}
        ::ttrek::web::core::install_component_routes $router
        ::ttrek::web::core::install $router [::ttrek::web::core::route_plan [::ttrek::web::core::manifest ttrek-web-payments] $prefix [self]]
    }
}

# Prepare a worker or an HTTP mount with isolated tenant state.
proc ::ttrek::web::payments::prepare_mount {args} {
    ::ttrek::web::payments::Service new {*}$args
}

# Register the billing routes and expose the service and its cleanup command.
proc ::ttrek::web::payments::mount {router context} {
    set options [::ttrek::web::core::mount_options $context]
    if {[dict exists $context dependencies ttrek-web-user]} {
        dict set options -user [dict get $context dependencies ttrek-web-user]
    }
    if {![dict exists $options -store] && [dict exists $options -user]} {
        dict set options -store [dict get $options -user -store]
    }
    set auth [dict get $options -user]
    if {[dict exists $context app manifest properties title] && ![dict exists $options -config title]} {
        dict set options -config title [dict get $context app manifest properties title]
    }
    if {[dict exists $context app manifest mounts ttrek-web-address-book]} {
        package require ttrek-web-address-book
        dict set options -config billing_addresses [list ::ttrek::web::address_book::billing_choices [dict get $auth -store]]
    }
    if {[dict exists $context platform settlePayment]} {
        dict set options -webhook_settled [list ::ttrek::web::payments::payment_settled \
            [dict get $context platform appWrite] [dict get $context platform settlePayment] [dict get $context app]]
    }
    set service [prepare_mount {*}$options]
    try {
        if {$router ne {}} {$service install $router}
        return [dict create service $service connection [dict get $options -store -connection] \
            templates [dict getdef $options -config templates {}] release [list $service destroy] \
            response [list ::ttrek::web::payments::finish_response $auth]]
    } on error {message opts} {
        $service destroy
        return -options $opts $message
    }
}

namespace eval ::ttrek::web::payments {
    foreach module {crypto catalog accounts groups checkout switching reloads invoices events billing http bindings} {
        source [file join $root library $module.tcl]
    }
    unset module
}
package provide ttrek-web-payments 0.2.6
