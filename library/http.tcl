# Build a typed JSON object from display strings for the autoescaping renderer.
proc ::ttrek::web::payments::strings {row} {
    set fields {}
    dict for {key value} $row {dict set fields $key [list S $value]}
    return [list M $fields]
}

# Build checkout controls with browser autocomplete tokens and accessible labels.
proc ::ttrek::web::payments::controls {fields {defaults {}}} {
    set labels {name name_on_card email email phone phone line1 street_address line2 apartment_or_suite city city state state_or_region postal_code zip_or_postal_code country country_code_2_letters}
    set tokens {name cc-name email email phone tel line1 address-line1 line2 address-line2 city address-level2
        state address-level1 postal_code postal-code country country}
    set result {}
    foreach key $fields {
        set type [dict getdef {email email phone tel} $key text]
        set row [dict create key $key label_key [dict get $labels $key] autocomplete [dict get $tokens $key] type $type value [dict getdef $defaults $key {}]]
        lappend result [strings $row]
    }
    return [list L $result]
}

# Compose the same named template set for a mounted service or artifact validation.
proc ::ttrek::web::payments::prepare_templates {{settings {}}} {
    variable root
    set validate [dict getdef $settings validate_templates true]
    if {![string is boolean -strict $validate]} {error "validate_templates must be a boolean"}
    set available [::ttrek::web::core::widget_templates]
    foreach name {layout-page.html.jinja assets.html.jinja billing.html.jinja checkout.html.jinja} {
        dict set available $name [::ttrek::web::core::read_text [file join $root templates $name]]
    }
    set available [dict merge $available [dict getdef $settings templates {}]]
    set master [dict getdef $settings master_template {}]
    if {$master ne {}} {dict set available layout-page.html.jinja $master}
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
    method page {view fields uid {request {}} {requestContext {}}} {
        set name ${view}.html.jinja
        set pagePrefix [lindex [dict get $fields prefix] 1]
        set assets [dict get $config assets_url]
        if {$assets eq {}} {set assets $pagePrefix/assets}
        set grants [::ttrek::web::user::permissions [dict get $users -store] $uid]
        set context [dict merge [::ttrek::web::i18n::package_fields ttrek-web-payments payments_ui $requestContext] [dict get $config properties] $fields [dict create \
            view [list S $view] brand [list S [dict get $config title]] assets [list S [string trimright $assets /]] \
            signed_in [list BOOL [expr {$uid ne {}}]] permissions [list L [lmap grant $grants {list S $grant}]]]]
        set context [::ttrek::web::core::layout_fields $context [dict get $config layout_context] $request $requestContext]
        set context [::ttrek::web::core::page_layout $context $requestContext]
        if {$view eq "checkout" && [lindex [dict get $fields mode] 1] ne "setup" &&
            [dict get $config use_stripe_customer_session] && [dict getdef [my Account $uid] customer {}] ne {}} {
            dict set context customer_session_url [list S $prefix/customer-session]
        }
        if {$view eq "checkout" || [lindex [dict getdef $fields recover {BOOL 0}] 1]} {
            dict set context stripe_module [list S [dict get [::ttrek::web::components::resolve stripe-js] module]]
        }
        set json [::tjson::typed_to_json [list M $context]]
        set renderer [dict get $config template_renderer]
        if {$renderer ne {}} {
            set html [{*}$renderer $name $json]
        } else {
            set html [::jinja2::render [dict get $templates $name] $json -templates $templates -path $name]
        }
        set result [::ttrek::web::core::response 200 $html]
        dict set result headers cache-control {private, no-store}
        set policy {
            {default-src 'self'} {script-src 'self' https://js.stripe.com https://*.js.stripe.com}
            {style-src 'self' 'unsafe-inline'} {frame-src https://*.stripe.com https://*.stripe.network}
            {connect-src 'self' https://*.stripe.com https://*.stripe.network}
            {img-src 'self' data: https://*.stripe.com} {base-uri 'none'} {frame-ancestors 'none'}
        }
        set formAction {form-action 'self'}
        if {$view eq "billing"} {
            # Include the document POST's redirect destinations.
            lappend formAction https://invoice.stripe.com https://pay.stripe.com
        }
        lappend policy $formAction
        dict set result headers content-security-policy [join $policy {; }]
        return $result
    }

    # Render a reserved local checkout with just the public Stripe key and quote.
    method CheckoutPage {uid csrf flow request context} {
        set terms [dict get $flow terms]
        set copy [::ttrek::web::i18n::labels ttrek-web-payments payments_ui $context]
        set title [expr {[dict get $flow mode] eq "setup" ? [dict get $copy save_a_payment_method] : [list S [dict get $flow title]]}]
        set view [dict create title $title controls [::ttrek::web::payments::controls $checkoutFields] \
            csrf [list S $csrf] prefix [list S $prefix] key [list S [dict get $config stripe_publishable_key]]]
        foreach attr {id mode link_wallet allowed_payment_methods} {dict set view $attr [list S [dict get $flow $attr]]}
        foreach attr {currency amount interval count credits setup_future_usage} {dict set view $attr [list S [dict getdef $terms $attr ""]]}
        if {[dict get $flow mode] ne "setup" && ![dict get $config use_stripe_customer_session]} {
            set cards {}
            dict for {id card} [my CheckoutCards [my Account $uid]] {
                lappend cards [::ttrek::web::payments::strings [dict create id $id label [dict get $card label] detail [dict get $card detail]]]
            }
            dict set view saved_cards [list L $cards]
        }
        set display ""
        if {[dict exists $terms amount]} {set display [::ttrek::web::payments::money [dict get $terms amount] [dict get $terms currency]]}
        dict set view total [list S $display]
        my page checkout $view $uid $request $context
    }

    # Render scoped billing history, catalog offers, and the account's reload settings.
    method BillingPage {uid csrf request context {historyOnly false} {refresh false}} {
        set copy [::ttrek::web::i18n::labels ttrek-web-payments payments_ui $context]
        set account [my Account $uid]
        set query {}
        if {[dict getdef $request queryString ""] ne ""} {
            set query [::ttrek::web::core::form [dict create headers {content-type application/x-www-form-urlencoded} \
                body [dict get $request queryString]] 4096]
        }
        set accountLabel [dict get $account support_id]
        set groups {}
        set switches {}
        set scheduled {}
        set offers {}
        set packs {}
        if {!$historyOnly} {
            if {$refresh} {
                try {
                    set catalog [my catalog]
                } trap STRIPE {message options} {
                    set codes [dict get $options -errorcode]
                    if {[lindex $codes 1] eq "HTTP" && [lindex $codes 2]<500} {return -options $options $message}
                    set catalog [my StoredCatalog]
                }
            } else {
                set catalog [my StoredCatalog]
                set snapshot [my StoredGroups $account]
                set groups [dict getdef $snapshot groups {}]
                set scheduled [dict getdef $snapshot scheduled {}]
                if {[dict getdef $snapshot switch_mode {}] eq [dict get $config subscription_switch_mode]} {
                    set switches [dict get $snapshot switches]
                }
            }
            foreach offer [dict values $catalog] {
                set group [dict get $offer subscription_group]
                if {$group ne {}} {
                    if {![dict exists $groups $group]} {
                        set state {state available}
                        if {$refresh} {set state [my BillingGroup $account $group]}
                        if {[dict get $state state] eq "occupied"} {
                            set sub [dict get $state subscription]
                            set change [my AttachedChange $sub]
                            dict set state attached $change
                            if {[dict getdef $change confirmed 0] && [dict getdef $sub metadata web_payments_change {}] ne [dict get $change id]} {
                                dict set scheduled [dict get $sub id] "[dict get $change label] on [::ttrek::web::payments::day [dict get $change effective]] UTC"
                            }
                        }
                        dict set groups $group $state
                    }
                    set state [dict get $groups $group]
                    if {$refresh && [dict get $state state] eq "occupied"} {
                        set sub [dict get $state subscription]
                        set option [my SwitchOption $sub $offer [dict get $state attached]]
                        if {$option ne {}} {dict lappend switches [dict get $sub id] $option}
                    }
                    if {[dict get $state state] ne "available"} {continue}
                }
                set terms [::ttrek::web::payments::quote $offer]
                set label [::ttrek::web::payments::money [dict get $offer amount] [dict get $offer currency]]
                if {[dict get $offer interval] ne ""} {set label [string map [list %price% $label %count% [dict get $offer count] %interval% [lindex [dict get $copy [dict get $offer interval]] 1]] [lindex [dict get $copy price_every_count_interval_s] 1]]}
                set row [dict create key [dict get $offer key] name [dict get $offer name] price $label credits [dict get $offer credits]]
                lappend offers [::ttrek::web::payments::strings $row]
                if {[dict get $offer credits]>0} {
                    dict set row tag [::ttrek::web::payments::quote_tag $terms]
                    lappend packs [::ttrek::web::payments::strings $row]
                }
            }
        }
        if {$refresh && !$historyOnly} {
            set displayGroups {}
            dict for {key state} $groups {dict set displayGroups $key [dict filter $state key state checkout_url]}
            set id [dict get $account id]
            set snapshot [dict create groups $displayGroups switches $switches scheduled $scheduled switch_mode [dict get $config subscription_switch_mode]]
            my Update wp_accounts {group_summary :summary} {id=:id} [dict create id $id summary [my Seal [list groups $id] $snapshot]]
        }
        set groupNotices {}
        foreach state [dict values $groups] {
            if {[dict get $state state] in {pending conflict unavailable}} {
                lappend groupNotices [::ttrek::web::payments::strings [dict filter $state key state checkout_url]]
            }
        }
        set sections {}
        set cards {}
        set resources {subscriptions subscriptions invoices invoices}
        if {[dict get $config billing_history_layout] eq "separate"} {
            lappend resources payment_intents payments charges charges
        }
        lappend resources payment_methods payment_methods
        foreach {resource name} $resources {
            set after ""
            if {[dict getdef $query section ""] eq $resource} {set after [dict getdef $query after ""]}
            if {$refresh} {
                set data [my history $uid $resource $after]
            } else {
                set data [my Cached $account $resource]
            }
            set rows {}
            set refundRows {}
            foreach row [dict get $data rows] {
                if {$resource eq "subscriptions"} {
                    set end [dict get $row end_at]
                    dict set row can_keep [expr {[dict get $row ending] && $end ne {} && $end > [clock seconds]}]
                }
                set fields [lindex [::ttrek::web::payments::strings $row] 1]
                if {$resource eq "charges"} {
                    foreach refund [dict getdef $row refunds {}] {
                        dict set refund label [dict get $row label]
                        lappend refundRows [::ttrek::web::payments::strings $refund]
                    }
                }
                dict unset fields refunds
                if {$resource eq "subscriptions" && (!$refresh || ![dict get $data cached])} {
                    set id [dict get $row id]
                    dict set fields switches [list L [dict getdef $switches $id {}]]
                    dict set fields scheduled [list S [dict getdef $scheduled $id {}]]
                }
                lappend rows [list M $fields]
                if {$resource eq "payment_methods" && [dict get $row type] eq "card"} {lappend cards [::ttrek::web::payments::strings $row]}
            }
            if {![llength $rows] && !($resource eq "subscriptions" && [llength $groupNotices])} {continue}
            lappend sections [list M [dict create label_key [list S $name] resource [list S $resource] rows [list L $rows] \
                next [list S [dict get $data next]] cached [list BOOL [expr {$refresh && [dict get $data cached]}]]]]
            if {[llength $refundRows]} {
                lappend sections [list M [dict create label_key {S refunds} resource {S refunds} rows [list L $refundRows] \
                    cached [list BOOL [expr {$refresh && [dict get $data cached]}]]]]
            }
        }
        if {$historyOnly} {
            return [my page billing [dict create title [dict get $copy billing] prefix [list S $prefix] csrf [list S $csrf] history_only {BOOL 1} account_label [list S $accountLabel] \
                sections [list L $sections]] $uid $request $context]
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
            set settings [string map [list %credits% [dict get $terms credits] %cost% $cost %minimum% [dict get $account minimum]] [lindex [dict get $copy buy_credits_credits_for_cost_when_the_balance_drops] 1]]
        }
        set view [dict create account_label [list S $accountLabel] group_notices [list L $groupNotices] title [dict get $copy billing] prefix [list S $prefix] csrf [list S $csrf] balance [list N [dict get $account balance]] \
            immediate [list BOOL [expr {"immediate" in $modes}]] period_end [list BOOL [expr {"period_end" in $modes}]] \
            sections [list L $sections] offers [list L $offers] packs [list L $packs] cards [list L $cards] \
            automatic [list BOOL [dict get $config auto_reload_enabled]] enabled [list BOOL $enabled] \
            agreement [list S $settings] notice [list S [::ttrek::web::i18n::display_message ttrek-web-payments $context [dict get $account notice]]] \
            recover [list BOOL [expr {[dict getdef $pending status ""] eq "action_required"}]] \
            key [list S [dict get $config stripe_publishable_key]]]
        dict set view switch_mode [list S [dict get $config subscription_switch_mode]]
        my page billing $view $uid $request $context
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
                billing_history {return [my BillingPage $uid $csrf $request $context true]}
                billing - billing_slash {return [my BillingPage $uid $csrf $request $context]}
                checkout {return [my CheckoutPage $uid $csrf [my checkout $uid [dict get $path offer] true] $request $context]}
                order {return [my CheckoutPage $uid $csrf [my reserved_order $uid [dict get $path id]] $request $context]}
                setup {return [my CheckoutPage $uid $csrf [my checkout $uid] $request $context]}
            }
        }
        set form [::ttrek::web::core::form $request 8192]
        if {![::ttrek::web::user::csrf $users verify $request $context [dict getdef $form csrf ""]]} {
            ::ttrek::web::payments::fail 403 "Invalid CSRF token."
        }
        set operation [expr {$action eq "refresh_history" ? "refresh" : $action}]
        ::ttrek::web::user::validate_form $request $form [dict get $operations $operation]
        switch -- $action {
            refresh - refresh_history {
                return [my BillingPage $uid [dict get $form csrf] $request $context [expr {$action eq "refresh_history"}] true]
            }
            document {
                set url [my OpenDocument [my Account $uid] [dict get $form record]]
                set response [::ttrek::web::payments::redirect $url]
                dict set response headers cache-control {private, no-store}
                dict set response headers referrer-policy no-referrer
                return $response
            }
            customer_session {
                set customer [dict getdef [my Account $uid] customer {}]
                if {![dict get $config use_stripe_customer_session] || $customer eq {}} {
                    ::ttrek::web::payments::fail 403 "Saved-card selection is unavailable for this checkout."
                }
                set session [$stripe customer_sessions create -params [list customer $customer \
                    {components[payment_element][enabled]} true {components[payment_element][features][payment_method_redisplay]} enabled]]
                set response [::ttrek::web::core::response 200 [::tjson::typed_to_json \
                    [::ttrek::web::payments::strings [dict create client_secret [dict get $session client_secret]]]] application/json]
                dict set response headers cache-control {private, no-store}
                return $response
            }
            submit - recover {
                if {$action eq "submit"} {set step [my submit $uid [dict get $form order] [dict getdef $form saved_card ""]]} else {set step [my recover $uid]}
                return [::ttrek::web::core::response 200 [::tjson::typed_to_json [::ttrek::web::payments::strings $step]] application/json]
            }
            switch {my switch_plan $uid [dict get $form subscription] [dict get $form offer] [dict get $form quote]}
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
        ::ttrek::web::core::response [lindex [dict get $opts -errorcode] 2] [::ttrek::web::i18n::error_text ttrek-web-payments $context $message $opts] text/plain
    } trap {WEB CORE} {message opts} - trap {WEB USER} {message opts} {
        ::ttrek::web::core::response [lindex [dict get $opts -errorcode] 2] [::ttrek::web::i18n::error_text ttrek-web-payments $context $message $opts] text/plain
    } trap {STRIPE WEBHOOK} {} {
        ::ttrek::web::core::response 400 [::ttrek::web::i18n::display_message ttrek-web-payments $context {Invalid webhook delivery.}] text/plain
    } trap {STRIPE HTTP 404} {} {
        ::ttrek::web::core::response 404 [::ttrek::web::i18n::display_message ttrek-web-payments $context {Billing item unavailable.}] text/plain
    } trap {STRIPE} {} {
        ::ttrek::web::core::response 502 [::ttrek::web::i18n::display_message ttrek-web-payments $context {Stripe could not complete this request.}] text/plain
    }
}
