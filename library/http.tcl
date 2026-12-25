# Destinations of the authenticated document POST's redirect.
proc ::ttrek::web::payments::document_origins {} {
    return {https://invoice.stripe.com https://pay.stripe.com}
}

# Static assets can be served before opening a configured payment service.
proc ::ttrek::web::payments::asset {file} {
    set types {checkout.js application/javascript progress.js application/javascript updates.js application/javascript billing.css text/css}
    if {![dict exists $types $file]} {return [::ttrek::web::core::response 404 "Asset not found." text/plain]}
    return [::ttrek::web::core::response 200 [::ttrek::web::core::read_text [file join $::ttrek::web::payments::root assets $file]] [dict get $types $file]]
}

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
    foreach name {layout-base.jinja layout-page.html.jinja assets.html.jinja billing.html.jinja checkout.html.jinja processing.html.jinja} {
        dict set available $name [::ttrek::web::core::read_text [file join $root templates $name]]
    }
    set master [dict getdef $settings master_template {}]
    # Keep explicit legacy masters on the body-block contract.
    if {$master ne {} || [dict exists $settings templates layout-page.html.jinja]} {
        foreach name {billing.html.jinja checkout.html.jinja processing.html.jinja} {
            set page [dict get $available $name]
            dict set available $name [string map [list layout-base.jinja layout-page.html.jinja {{% block content %}} {{% block body %}}] $page]
        }
    }
    set available [dict merge $available [dict getdef $settings templates {}]]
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

# Build presentation fields using the same scoped command available to application handlers.
proc ::ttrek::web::payments::billing_fields {payments prefix csrf context historyOnly showPlans} {
    set scope [expr {$historyOnly ? "history_only" : "full"}]
    set summary [{*}$payments billing_summary $scope]
    set copy [::ttrek::web::i18n::labels ttrek-web-payments payments_ui $context]
    set accountLabel [dict get $summary support_id]
    set groups [dict getdef $summary groups {}]
    set scheduled [dict getdef $summary scheduled {}]
    set switches [dict getdef $summary switches {}]
    set offers {}
    set labels {payment_failures payment_failures subscriptions subscriptions invoices invoices payment_intents payments charges charges payment_methods payment_methods}
    if {!$historyOnly} {
        set catalog [{*}$payments catalog]
        set reload [::ttrek::web::payments::reload_form $prefix $summary $catalog]
        foreach offer [dict values $catalog] {
            if {!$showPlans && [dict get $offer interval] ne {}} {continue}
            set group [dict get $offer subscription_group]
            if {$group ne {} && [dict getdef $groups $group state available] ne "available"} {continue}
            set label [::ttrek::web::payments::money [dict get $offer amount] [dict get $offer currency]]
            if {[dict get $offer interval] ne ""} {set label [string map [list %price% $label %count% [dict get $offer count] %interval% [lindex [dict get $copy [dict get $offer interval]] 1]] [lindex [dict get $copy price_every_count_interval_s] 1]]}
            set row [dict create key [dict get $offer key] name [dict get $offer name] checkout_url [dict get $offer checkout_url] \
                price $label credits [dict get $offer credits]]
            lappend offers [::ttrek::web::payments::strings $row]
        }
    }
    set groupNotices {}
    foreach state [dict values $groups] {
        if {[dict get $state state] in {pending conflict unavailable}} {
            lappend groupNotices [::ttrek::web::payments::strings [dict filter $state key state checkout_url]]
        }
    }
    set sections {}
    lassign [clock format [clock seconds] -gmt 1 -format {%Y %N}] currentYear currentMonth
    dict for {resource data} [dict get $summary sections] {
        set name [dict get $labels $resource]
        set rows {}
        set refundRows {}
        foreach row [dict get $data rows] {
            if {$resource in {charges payment_intents} && [dict getdef $row status {}] in {failed requires_payment_method}} {continue}
            if {$resource eq "subscriptions"} {
                set end [dict get $row end_at]
                dict set row can_keep [expr {[dict get $row ending] && $end ne {} && $end > [clock seconds]}]
            }
            set fields [lindex [::ttrek::web::payments::strings $row] 1]
            if {$resource eq "payment_methods"} {
                dict set fields can_edit_expiry [list BOOL [expr {
                    !$historyOnly && [dict getdef $row type {}] eq "card" &&
                    [dict getdef $row allow_redisplay {}] eq "always" && [dict getdef $row saved_card {}] ne {} &&
                    [dict getdef $row exp_year {}] eq $currentYear &&
                    [string trimleft [dict getdef $row exp_month {}] 0] eq $currentMonth
                }]]
            }
            if {$resource eq "charges"} {
                foreach refund [dict getdef $row refunds {}] {
                    dict set refund label [dict get $row label]
                    lappend refundRows [::ttrek::web::payments::strings $refund]
                }
            }
            dict unset fields refunds
            if {$resource eq "subscriptions" && ![dict getdef $data offline 0]} {
                set id [dict get $row id]
                dict set fields switches [list L [lmap option [dict getdef $switches $id {}] {::ttrek::web::payments::strings $option}]]
                dict set fields scheduled [list S [dict getdef $scheduled $id {}]]
            }
            lappend rows [list M $fields]
        }
        if {![llength $rows] && [dict get $data next] eq {} && !($resource eq "subscriptions" && [llength $groupNotices])} {continue}
        lappend sections [list M [dict create label_key [list S $name] resource [list S $resource] rows [list L $rows] \
            next [list S [dict get $data next]] cached [list BOOL [dict getdef $data offline 0]]]]
        if {[llength $refundRows]} {
            lappend sections [list M [dict create label_key {S refunds} resource {S refunds} rows [list L $refundRows] \
                cached [list BOOL [dict getdef $data offline 0]]]]
        }
    }
    if {$historyOnly} {
        return [dict create title [dict get $copy billing] prefix [list S $prefix] csrf [list S $csrf] history_only {BOOL 1} account_label [list S $accountLabel] \
            sections [list L $sections]]
    }
    set packs [lmap pack [dict get $reload packs] {
        dict set pack price [::ttrek::web::payments::money [dict get $pack amount] [dict get $pack currency]]
        ::ttrek::web::payments::strings $pack
    }]
    set cards [lmap card [dict get $reload cards] {::ttrek::web::payments::strings $card}]
    set modes [dict get $summary cancellation_modes]
    set enabled [dict get $summary enabled]
    set settings ""
    if {$enabled} {
        set terms [dict get $summary agreement]
        set cost [::ttrek::web::payments::money [dict get $terms amount] [dict get $terms currency]]
        set settings [string map [list %credits% [dict get $terms credits] %cost% $cost %minimum% [dict get $summary minimum]] [lindex [dict get $copy buy_credits_credits_for_cost_when_the_balance_drops] 1]]
    }
    set view [dict create account_label [list S $accountLabel] group_notices [list L $groupNotices] title [dict get $copy billing] prefix [list S $prefix] csrf [list S $csrf] balance [list N [dict get $summary balance]] \
        immediate [list BOOL [expr {"immediate" in $modes}]] period_end [list BOOL [expr {"period_end" in $modes}]] \
        sections [list L $sections] offers [list L $offers] packs [list L $packs] cards [list L $cards] \
        reload_action [list S [dict get $reload action]] automatic [list BOOL [dict get $summary automatic]] enabled [list BOOL $enabled] \
        agreement [list S $settings] notice [list S [::ttrek::web::i18n::display_message ttrek-web-payments $context [dict get $summary notice]]] \
        recover [list BOOL [dict get $summary recover]] reload_id [list S [dict getdef $summary reload_id {}]] \
        key [list S [dict get $summary publishable_key]]]
    dict set view switch_mode [list S [dict get $summary switch_mode]]
    return $view
}

oo::define ::ttrek::web::payments::Service {
    # Render an authenticated payment page with this mount's layout and Stripe policy.
    method page {view fields uid {request {}} {requestContext {}}} {
        set name ${view}.html.jinja
        set pagePrefix [lindex [dict get $fields prefix] 1]
        if {$view eq "checkout"} {dict set fields processing_url [list S "$prefix/processing/[lindex [dict get $fields id] 1]"]}
        set assets [dict get $config assets_url]
        if {$assets eq {}} {set assets $pagePrefix/assets}
        set grants [::ttrek::web::user::permissions [dict get $users -store] $uid]
        set context [dict merge [::ttrek::web::i18n::package_fields ttrek-web-payments payments_ui $requestContext] [dict get $config properties] $fields [dict create \
            view [list S $view] brand [list S [dict get $config title]] assets [list S [string trimright $assets /]] \
            signed_in [list BOOL [expr {$uid ne {}}]] permissions [list L [lmap grant $grants {list S $grant}]]]]
        set context [::ttrek::web::core::layout_fields $context [dict get $config layout_context] $request $requestContext]
        set context [::ttrek::web::core::page_layout $context $requestContext]
        if {$view eq "checkout" && [dict get $config billing_addresses] ne {}} {
            set fieldsShown [lmap control [lindex [dict get $fields controls] 1] {lindex [dict get [lindex $control 1] key] 1}]
            dict set context billing_addresses [{*}[dict get $config billing_addresses] $uid $fieldsShown]
        }
        if {$view eq "checkout" && [lindex [dict get $fields mode] 1] ne "setup"} {
            set cards {}
            foreach card [my saved_cards $uid [lindex [dict get $fields mode] 1]] {
                lappend cards [::ttrek::web::payments::strings $card]
            }
            dict set context saved_cards [list L $cards]
        }
        if {$view eq "billing"} {
            dict set context clipboard_module [list S [dict get [::ttrek::web::components::resolve clipboard] module]]
        }
        if {$view eq "checkout" || [lindex [dict getdef $fields recover {BOOL 0}] 1]} {
            dict set context stripe_module [list S [dict get [::ttrek::web::components::resolve stripe-js] module]]
        }
        set json [::tjson::typed_to_json [list M [::ttrek::web::core::browser_fields $context]]]
        set renderer [dict get $config template_renderer]
        if {$renderer ne {}} {
            set html [{*}$renderer $name $json]
        } else {
            set html [::jinja2::render [dict get $templates $name] $json -templates $templates -path $name]
        }
        set result [::ttrek::web::core::response 200 $html]
        dict set result headers cache-control {private, no-store}
        set origins {}
        if {$view eq "billing"} {set origins [::ttrek::web::payments::document_origins]}
        dict set result headers content-security-policy [::ttrek::web::components::browser_policy native stripe-js $origins]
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
        set display ""
        if {[dict exists $terms amount]} {set display [::ttrek::web::payments::money [dict get $terms amount] [dict get $terms currency]]}
        dict set view total [list S $display]
        my page checkout $view $uid $request $context
    }

    method PagePayments {uid {pages {}}} {
        set backend [namespace code [list my LocalRead $uid $pages]]
        return [list ::ttrek::web::payments::safe_interp_payments $prefix {expr true} account_read $backend]
    }

    method LocalRead {uid pages operation args} {
        if {$operation eq "billing_summary" && $pages ne {}} {
            set scope [expr {[llength $args] ? [lindex $args 0] : "full"}]
            return [my BillingSummary $uid $scope $pages]
        }
        ::ttrek::web::payments::read_account [self] $uid $operation {*}$args
    }

    method BillingPage {uid csrf request context {historyOnly false} {pages {}}} {
        set query [dict getdef $request queryStringParameters {}]
        if {[dict getdef $request queryString {}] ne {}} {
            set query [::ttrek::web::core::form [dict create headers {content-type application/x-www-form-urlencoded} body [dict get $request queryString]] 4096]
        }
        if {[dict getdef $query after {}] ne {}} {
            set account [my Account $uid]
            set section [dict getdef $query section {}]
            if {$section ni [my BillingResources]} {::ttrek::web::payments::fail 400 "Invalid billing history section."}
            foreach resource [my BillingResources] {
                set cursor [expr {$resource eq $section ? [dict get $query after] : {}}]
                dict set pages $resource [my CachedPage $account $resource $cursor]
            }
        }
        set payments [my PagePayments $uid $pages]
        set fields [::ttrek::web::payments::billing_fields $payments $prefix $csrf $context $historyOnly [dict get $config billing_show_plans]]
        my page billing $fields $uid $request $context
    }

    # Authenticate browser actions and route signed webhooks independently of browser sessions.
    method handle {action request context path} {
        if {$action eq "asset"} {
            return [::ttrek::web::payments::asset [dict get $path file]]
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
            if {$action eq "processing"} {
                set id [dict get $path id]
                set state [my payment_status $uid $id]
                if {[::ttrek::web::core::header $request accept] eq "application/json"} {
                    set response [::ttrek::web::core::response 200 [::tjson::typed_to_json [::ttrek::web::payments::strings [list status $state]]] application/json]
                    dict set response headers cache-control {private, no-store}
                } else {
                    set fields [dict create title {S Checkout} prefix [list S $prefix] status [list S $state] id [list S $id]]
                    set response [my page processing $fields $uid $request $context]
                }
                dict set response headers referrer-policy no-referrer
                return $response
            }
            set csrf [::ttrek::web::user::csrf $users issue $request $context {}]
            switch -- $action {
                billing_history {return [my BillingPage $uid $csrf $request $context true]}
                billing - billing_slash {return [my BillingPage $uid $csrf $request $context [expr {[dict get $config billing_history_layout] eq "invoices_only"}]]}
                checkout {return [my CheckoutPage $uid $csrf [my offer_checkout $uid [dict get $path offer]] $request $context]}
                order {
                    set id [dict get $path id]
                    if {![regexp {^checkout_[A-Za-z0-9]{27}$} $id]} {::ttrek::web::payments::fail 404 "Checkout not found."}
                    return [my CheckoutPage $uid $csrf [{*}[my PagePayments $uid] checkout_details $id] $request $context]
                }
                setup {return [my CheckoutPage $uid $csrf [my setup_checkout $uid] $request $context]}
            }
        }
        set form [::ttrek::web::core::form $request 8192]
        if {![::ttrek::web::user::csrf $users verify $request $context [dict getdef $form csrf ""]]} {
            ::ttrek::web::payments::fail 403 "Invalid CSRF token."
        }
        set schema [expr {$action eq "pay_invoice" ? "document" : $action}]
        ::ttrek::web::user::validate_form $request $form [dict get $operations $schema]
        switch -- $action {
            pay_invoice {
                set flow [my pay_invoice $uid [dict get $form record]]
                return [::ttrek::web::payments::redirect "$prefix/orders/[dict get $flow id]"]
            }
            document {
                set url [my open_document $uid [dict get $form record]]
                set response [::ttrek::web::payments::redirect $url]
                dict set response headers cache-control {private, no-store}
                dict set response headers referrer-policy no-referrer
                return $response
            }
            submit - recover {
                if {$action eq "submit"} {set step [my submit $uid [dict get $form order] [dict getdef $form saved_card ""]]} else {set step [my recover $uid]}
                return [::ttrek::web::core::response 200 [::tjson::typed_to_json [::ttrek::web::payments::strings $step]] application/json]
            }
            update_card_expiry {my update_card_expiry $uid [dict get $form saved_card] [dict get $form exp_month] [dict get $form exp_year]}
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
