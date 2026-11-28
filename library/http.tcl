# Build a typed JSON object from display strings for the autoescaping renderer.
proc ::ttrek::web::payments::strings {row} {
    set fields {}
    dict for {key value} $row {dict set fields $key [list S $value]}
    return [list M $fields]
}

# Build checkout controls with browser autocomplete tokens and accessible labels.
proc ::ttrek::web::payments::controls {fields {defaults {}}} {
    set labels {name {Name on card} email Email phone Phone line1 {Street address} line2 {Apartment or suite}
        city City state {State or region} postal_code {ZIP or postal code} country {Country code (2 letters)}}
    set tokens {name cc-name email email phone tel line1 address-line1 line2 address-line2 city address-level2
        state address-level1 postal_code postal-code country country}
    set result {}
    foreach key $fields {
        set type [dict getdef {email email phone tel} $key text]
        set row [dict create key $key label [dict get $labels $key] autocomplete [dict get $tokens $key] type $type value [dict getdef $defaults $key {}]]
        lappend result [strings $row]
    }
    return [list L $result]
}

# Compose the same named template set for a mounted service or artifact validation.
proc ::ttrek::web::payments::prepare_templates {{settings {}}} {
    variable root
    set validate [dict getdef $settings validate_templates true]
    if {![string is boolean -strict $validate]} {error "validate_templates must be a boolean"}
    set available {}
    foreach name {page.html.jinja assets.html.jinja billing.html.jinja checkout.html.jinja} {
        dict set available $name [::ttrek::web::core::read_text [file join $root templates $name]]
    }
    set available [dict merge $available [dict getdef $settings templates {}]]
    set master [dict getdef $settings master_template {}]
    if {$master ne {}} {dict set available page.html.jinja $master}
    if {$validate} {
        dict for {name source} $available {::jinja2::validate $source -templates $available -path $name}
    }
    return $available
}

# Issue a same-site redirect after a billing mutation or Stripe return.
proc ::ttrek::web::payments::redirect {prefix} {
    set r [::ttrek::web::core::response 303 {}]
    dict set r headers location $prefix
    return $r
}

oo::define ::ttrek::web::payments::Service {
    # Render an authenticated payment page with this mount's layout and Stripe policy.
    method page {view fields uid} {
        set name ${view}.html.jinja
        set pagePrefix [lindex [dict get $fields prefix] 1]
        set assets [dict get $config assets_url]
        if {$assets eq {}} {set assets $pagePrefix/assets}
        set grants [::ttrek::web::user::permissions [dict get $users -store] $uid]
        set context [dict merge [dict get $config properties] $fields [dict create \
            view [list S $view] brand [list S [dict get $config title]] assets [list S [string trimright $assets /]] \
            signed_in [list BOOL [expr {$uid ne {}}]] permissions [list L [lmap grant $grants {list S $grant}]]]]
        set json [::tjson::typed_to_json [list M $context]]
        set renderer [dict get $config template_renderer]
        if {$renderer ne {}} {
            set html [{*}$renderer $name $json]
        } else {
            set html [::jinja2::render [dict get $templates $name] $json -templates $templates -path $name]
        }
        set result [::ttrek::web::core::response 200 $html]
        dict set result headers content-security-policy [join {
            {default-src 'self'} {script-src 'self' https://js.stripe.com https://*.js.stripe.com}
            {style-src 'self' 'unsafe-inline'} {frame-src https://*.stripe.com https://*.stripe.network}
            {connect-src 'self' https://*.stripe.com https://*.stripe.network}
            {img-src 'self' data: https://*.stripe.com} {base-uri 'none'} {form-action 'self'} {frame-ancestors 'none'}
        } {; }]
        return $result
    }

    # Render a reserved local checkout with just the public Stripe key and quote.
    method CheckoutPage {uid csrf flow} {
        set terms [dict get $flow terms]
        set view [dict create title [list S [dict get $flow title]] controls [::ttrek::web::payments::controls $checkoutFields] \
            csrf [list S $csrf] prefix [list S $prefix] key [list S [dict get $config stripe_publishable_key]]]
        foreach attr {id mode link_wallet allowed_payment_methods} {dict set view $attr [list S [dict get $flow $attr]]}
        foreach attr {currency amount interval count credits setup_future_usage} {dict set view $attr [list S [dict getdef $terms $attr ""]]}
        if {[dict get $flow mode] ne "setup"} {
            set account [my Account $uid]
            set customer [dict getdef $account customer ""]
            if {![dict get $config use_stripe_customer_session]} {
                set cards {}
                dict for {id card} [my CheckoutCards $account] {
                    lappend cards [::ttrek::web::payments::strings [dict create id $id label [dict get $card label] detail [dict get $card detail]]]
                }
                dict set view saved_cards [list L $cards]
            } elseif {$customer ne ""} {
                set session [$stripe customer_sessions create -params [list customer $customer \
                    {components[payment_element][enabled]} true \
                    {components[payment_element][features][payment_method_redisplay]} enabled]]
                dict set view customer_session [list S [dict get $session client_secret]]
            }
        }
        set display ""
        if {[dict exists $terms amount]} {set display [::ttrek::web::payments::money [dict get $terms amount] [dict get $terms currency]]}
        dict set view total [list S $display]
        set response [my page checkout $view $uid]
        dict set response headers cache-control {private, no-store}
        return $response
    }

    # Render scoped billing history, catalog offers, and the account's reload settings.
    method BillingPage {uid csrf request {historyOnly false}} {
        set account [my Account $uid]
        set query {}
        if {[dict getdef $request queryString ""] ne ""} {
            set query [::ttrek::web::core::form [dict create headers {content-type application/x-www-form-urlencoded} \
                body [dict get $request queryString]] 4096]
        }
        set offers {}
        set packs {}
        if {!$historyOnly} {
            try {
                set catalog [my catalog]
            } trap {STRIPE} {message opts} {
                set codes [dict get $opts -errorcode]
                if {[lindex $codes 1] eq "HTTP" && [lindex $codes 2]<500} {return -options $opts $message}
                set catalog [dict getdef [lindex [my Select wp_catalog {offers} {}] 0] offers {}]
            }
            foreach offer [dict values $catalog] {
                set terms [::ttrek::web::payments::quote $offer]
                set label [::ttrek::web::payments::money [dict get $offer amount] [dict get $offer currency]]
                if {[dict get $offer interval] ne ""} {append label " every [dict get $offer count] [dict get $offer interval](s)"}
                set row [dict create key [dict get $offer key] name [dict get $offer name] price $label credits [dict get $offer credits]]
                lappend offers [::ttrek::web::payments::strings $row]
                if {[dict get $offer credits]>0} {
                    dict set row tag [::ttrek::web::payments::quote_tag $terms]
                    lappend packs [::ttrek::web::payments::strings $row]
                }
            }
        }
        set sections {}
        set cards {}
        foreach {resource name} {subscriptions Subscriptions payment_intents Payments charges Charges invoices Invoices payment_methods {Payment methods}} {
            set after ""
            if {[dict getdef $query section ""] eq $resource} {set after [dict getdef $query after ""]}
            set data [my history $uid $resource $after]
            set rows {}
            foreach row [dict get $data rows] {
                lappend rows [::ttrek::web::payments::strings $row]
                if {$resource eq "payment_methods" && [dict get $row type] eq "card"} {lappend cards [::ttrek::web::payments::strings $row]}
            }
            lappend sections [list M [dict create name [list S $name] resource [list S $resource] rows [list L $rows] \
                next [list S [dict get $data next]] cached [list BOOL [dict get $data cached]]]]
        }
        if {$historyOnly} {
            return [my page billing [dict create title {S Billing} prefix [list S $prefix] history_only {BOOL 1} \
                sections [list L $sections]] $uid]
        }
        set pending [lindex [my Select wp_orders {status} {id=:id AND account=:account} \
            [dict create id [dict get $account reload_id] account [dict get $account id]]] 0]
        set modes [dict get $config cancellation_modes]
        set enabled [dict get $account enabled]
        set settings ""
        if {$enabled} {
            set agreement [lindex [my Select wp_consents {quote} {id=:id AND account=:account} \
                [dict create id [dict get $account consent] account [dict get $account id]]] 0]
            set terms [dict get $agreement quote]
            set cost [::ttrek::web::payments::money [dict get $terms amount] [dict get $terms currency]]
            set settings "Buy [dict get $terms credits] credits for $cost when the balance drops below [dict get $account minimum]."
        }
        set view [dict create title {S Billing} prefix [list S $prefix] csrf [list S $csrf] balance [list N [dict get $account balance]] \
            immediate [list BOOL [expr {"immediate" in $modes}]] period_end [list BOOL [expr {"period_end" in $modes}]] \
            sections [list L $sections] offers [list L $offers] packs [list L $packs] cards [list L $cards] \
            automatic [list BOOL [dict get $config auto_reload_enabled]] enabled [list BOOL $enabled] \
            agreement [list S $settings] notice [list S [dict get $account notice]] \
            recover [list BOOL [expr {[dict getdef $pending status ""] eq "action_required"}]] \
            key [list S [dict get $config stripe_publishable_key]]]
        my page billing $view $uid
    }

    # Authenticate browser actions and route signed webhooks independently of browser sessions.
    method handle {action request context path} {
        if {$action eq "asset"} {
            set file [dict get $path file]
            set types {checkout.js application/javascript billing.css text/css}
            if {![dict exists $types $file]} {::ttrek::web::payments::fail 404 "Asset not found."}
            return [::ttrek::web::core::response 200 [::ttrek::web::core::read_text [file join $::ttrek::web::payments::root assets $file]] [dict get $types $file]]
        }
        if {$action eq "webhook"} {
            if {[dict exists $request rawBody]} {
                set bytes [dict get $request rawBody]
            } elseif {[dict getdef $request isBase64Encoded 0]} {
                if {[catch {binary decode base64 -strict [dict get $request body]} bytes]} {::ttrek::web::payments::fail 400 "Invalid request body."}
            } else {set bytes [encoding convertto utf-8 [dict getdef $request body ""]]}
            my webhook $bytes [::ttrek::web::core::header $request stripe-signature]
            return [::ttrek::web::core::response 200 OK text/plain]
        }
        if {$action eq "return"} {return [::ttrek::web::payments::redirect $prefix]}
        set user [::ttrek::web::user::current_user $users $request $context]
        if {$user eq {}} {::ttrek::web::payments::fail 401 "Sign in to access billing."}
        set uid [dict get $user id]
        if {[dict get $request method] eq "GET"} {
            set csrf [::ttrek::web::user::csrf $users issue $request $context {}]
            switch -- $action {
                billing_history {return [my BillingPage $uid $csrf $request true]}
                billing - billing_slash {return [my BillingPage $uid $csrf $request]}
                checkout {return [my CheckoutPage $uid $csrf [my checkout $uid [dict get $path offer]]]}
                order {return [my CheckoutPage $uid $csrf [my reserved_order $uid [dict get $path id]]]}
                setup {return [my CheckoutPage $uid $csrf [my checkout $uid]]}
            }
        }
        set form [::ttrek::web::core::form $request 8192]
        if {![::ttrek::web::user::csrf $users verify $request $context [dict getdef $form csrf ""]]} {
            ::ttrek::web::payments::fail 403 "Invalid CSRF token."
        }
        ::ttrek::web::user::validate_form $request $form [dict get $operations $action]
        switch -- $action {
            submit - recover {
                if {$action eq "submit"} {set step [my submit $uid [dict get $form order] [dict getdef $form saved_card ""]]} else {set step [my recover $uid]}
                return [::ttrek::web::core::response 200 [::tjson::typed_to_json [::ttrek::web::payments::strings $step]] application/json]
            }
            cancel {my cancel $uid [dict getdef $form subscription ""] [dict getdef $form mode ""]}
            preferences {
                if {[dict getdef $form enabled ""] eq "0"} {
                    my preferences $uid 0
                } elseif {[dict getdef $form consent ""] eq "yes"} {
                    lassign [split [dict getdef $form pack ""] ~] key tag
                    my preferences $uid 1 [dict getdef $form minimum ""] $key [dict getdef $form method ""] $tag
                } else {::ttrek::web::payments::fail 400 "Consent is required for off-session reloads."}
            }
            default {::ttrek::web::payments::fail 405 "Unsupported billing action."}
        }
        ::ttrek::web::payments::redirect $prefix
    }
}

# Convert known billing errors to bounded responses without exposing provider payloads or credentials.
proc ::ttrek::web::payments::dispatch {service action request context path} {
    try {
        $service handle $action $request $context $path
    } trap {WEB PAYMENTS} {message opts} {
        ::ttrek::web::core::response [lindex [dict get $opts -errorcode] 2] $message text/plain
    } trap {WEB CORE} {message opts} - trap {WEB USER} {message opts} {
        ::ttrek::web::core::response [lindex [dict get $opts -errorcode] 2] $message text/plain
    } trap {STRIPE WEBHOOK} {} {
        ::ttrek::web::core::response 400 "Invalid webhook delivery." text/plain
    } trap {STRIPE HTTP 404} {} {
        ::ttrek::web::core::response 404 "Billing item unavailable." text/plain
    } trap {STRIPE} {} {
        ::ttrek::web::core::response 502 "Stripe could not complete this request." text/plain
    }
}
