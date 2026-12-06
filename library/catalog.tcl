# Normalize a fixed Stripe price or legacy plan into a single purchasable unit.
proc ::ttrek::web::payments::price_offer {resource price product} {
    if {![dict getdef $price active 1] || ![dict getdef $product active 1] ||
        [dict getdef $price billing_scheme per_unit] ne "per_unit" ||
        [dict getdef $price transform_quantity ""] ne "" || [dict getdef $price transform_usage ""] ne ""} {return {}}
    set id [dict get $price id]
    set key [dict getdef $price lookup_key ""]
    if {$key eq ""} {set key $id}
    set recurring [dict getdef $price recurring {}]
    set amount [dict getdef $price unit_amount ""]
    if {$resource eq "plans"} {
        set amount [dict getdef $price amount ""]
        set recurring $price
    }
    set interval [dict getdef $recurring interval ""]
    set count [dict getdef $recurring interval_count 1]
    set credits [dict getdef $price metadata credits 0]
    set currency [dict get $price currency]
    if {$interval ni {{} day week month year} || [dict getdef $recurring usage_type licensed] ne "licensed" ||
        ![regexp {^[1-9][0-9]*$} $count] || ![regexp {^(0|[1-9][0-9]{0,7})$} $amount] ||
        ($interval eq "" && $amount == 0) || ![regexp {^[a-z]{3}$} $currency] ||
        ![regexp {^(0|[1-9][0-9]{0,8})$} $credits] || ($interval ne "" && $credits != 0)} {return {}}
    if {![regexp {^[A-Za-z0-9_-]{1,128}$} $key]} {error "invalid catalog lookup key"}
    set group [dict getdef $price metadata subscription_group {}]
    if {$group ne {} && ($interval eq {} || ![regexp {^[A-Za-z0-9_-]{1,128}$} $group])} {
        error "Invalid subscription group on price $id"
    }
    return [dict create subscription_group $group key $key resource $resource id $id product [dict get $product id] \
        name [dict get $product name] amount $amount currency $currency interval $interval count $count credits $credits]
}

# Load the configured Stripe-shaped catalog and reject ambiguous or broken references.
proc ::ttrek::web::payments::read_catalog {file} {
    set json [::ttrek::web::core::read_text $file]
    lassign [::tjson::json_to_typed $json] type tree
    if {$type ne "M" || [lindex [dict get $tree products] 0] ne "L"} {error "expected a products array"}
    set products {}
    set items [::tjson::typed_to_simple [list M $tree]]
    foreach product [dict get $items products] {
        set id [dict get $product id]
        if {$id eq "" || [dict get $product name] eq "" || [dict exists $products $id]} {error "invalid or duplicate product"}
        dict set products $id $product
    }
    set offers {}
    set ids {}
    foreach resource {prices plans} {
        if {![dict exists $tree $resource]} {continue}
        if {[lindex [dict get $tree $resource] 0] ne "L"} {error "expected a $resource array"}
        foreach price [dict get $items $resource] {
            set id [dict get $price id]
            if {$id eq "" || [dict exists $ids $id]} {error "empty or duplicate price/plan ID"}
            dict set ids $id 1
            set product [dict get $products [dict get $price product]]
            if {![dict getdef $price active 1] || ![dict getdef $product active 1]} {continue}
            set offer [price_offer $resource $price $product]
            if {$offer eq {}} {error "unsupported catalog terms for $id"}
            set key [dict get $offer key]
            if {[dict exists $offers $key]} {error "duplicate catalog key: $key"}
            dict set offers $key $offer
        }
    }
    return $offers
}

# Keep only the fields to which the customer agreed, in a stable order.
proc ::ttrek::web::payments::quote {offer} {
    set terms {}
    foreach key {resource id product amount currency interval count credits} {dict set terms $key [dict get $offer $key]}
    if {[dict getdef $offer subscription_group {}] ne {}} {dict set terms subscription_group [dict get $offer subscription_group]}
    return $terms
}

oo::define ::ttrek::web::payments::Service {
    # Keep the last complete public catalog for billing pages during a Stripe outage.
    method StoreCatalog {offers} {
        set params [dict create id [::ttrek::web::payments::new_id catalog] offers $offers]
        ::tpersist::db_transaction $db {
            if {![my Insert wp_catalog {id :id offers :offers} $params tenant]} {
                my Update wp_catalog {offers :offers} {offers<>:offers} [dict create offers $offers]
            }
        }
        return $offers
    }

    method StoredCatalog {} {
        if {[dict get $config catalog_file] ne {}} {return $fileOffers}
        return [dict getdef [lindex [my Select wp_catalog offers {}] 0] offers {}]
    }

    # List configured offers or read all active fixed prices with their products.
    method catalog {} {
        my Payment sync_catalog SyncCatalog
    }

    method SyncCatalog {client} {
        if {[dict get $config catalog_file] ne ""} {return $fileOffers}
        set offers {}
        set params {active true limit 100 {expand[]} data.product}
        while {1} {
            set page [$client prices list -params $params]
            foreach price [dict get $page data] {
                set offer [::ttrek::web::payments::price_offer prices $price [dict get $price product]]
                if {$offer eq {}} {continue}
                set key [dict get $offer key]
                if {[dict exists $offers $key]} {error "duplicate Stripe lookup key"}
                dict set offers $key $offer
            }
            if {![dict get $page has_more]} {return [my StoreCatalog $offers]}
            dict set params starting_after [dict get [lindex [dict get $page data] end] id]
        }
    }

    # A single Stripe request creates both objects. Concurrent identical requests share its key.
    method create_offer {uid key nickname amount currency {interval {}} {group {}}} {
        my Payment create_offer CreateOffer $uid $key $nickname $amount $currency $interval $group
    }

    method CreateOffer {client uid key nickname amount currency {interval {}} {group {}}} {
        ::ttrek::web::payments::validate_offer $key $nickname $amount $currency $interval $group
        if {[dict get $config catalog_file] ne {}} {
            ::ttrek::web::payments::fail 409 "This mount uses a file catalog."
        }
        set page [$client prices list -params [list {lookup_keys[]} $key {expand[]} data.product limit 1]]
        if {[llength [dict get $page data]]} {
            set price [lindex [dict get $page data] 0]
            set offer [::ttrek::web::payments::price_offer prices $price [dict get $price product]]
            if {$offer eq {} || [dict get $offer key] ne $key || [dict get $offer amount] ne $amount ||
                [dict get $offer currency] ne $currency || [dict get $offer interval] ne $interval ||
                [dict get $offer subscription_group] ne $group || [dict get $offer count] != 1 || [dict get $offer credits] != 0 ||
                [dict getdef $price nickname {}] ni [list {} $nickname]} {
                ::ttrek::web::payments::fail 409 "An offer with different terms already uses this lookup key."
            }
        } else {
            set fields [list lookup_key $key nickname $nickname {product_data[name]} $nickname \
                unit_amount $amount currency $currency {expand[]} product]
            if {$interval ne {}} {dict set fields {recurring[interval]} $interval}
            if {$group ne {}} {dict set fields {metadata[subscription_group]} $group}
            set token [::ttrek::web::payments::quote_tag [list create_offer $tenant $fields]]
            set price [$client prices create -params $fields -idempotency_key $token]
        }
        # Publish the catalog used by checkout GET before returning its link.
        my catalog
        return [dict create product_id [dict get $price product id] price_id [dict get $price id] lookup_key $key]
    }

    # Resolve the offer by its server-controlled catalog key.
    method Offer {key {stored false}} {
        if {$stored} {set offers [my StoredCatalog]} else {set offers [my catalog]}
        if {![dict exists $offers $key]} {::ttrek::web::payments::fail 404 "Offer unavailable."}
        return [dict get $offers $key]
    }

    # Check the current catalog and Stripe terms against the displayed or consented quote.
    method CheckQuote {client key terms} {
        set offer [my Offer $key]
        if {[dict get $config catalog_file] ne ""} {
            set resource [dict get $offer resource]
            set price [$client $resource retrieve [dict get $offer id] -params {{expand[]} product}]
            dict set price metadata credits [dict get $offer credits]
            dict set price metadata subscription_group [dict get $offer subscription_group]
            set remote [::ttrek::web::payments::price_offer $resource $price [dict get $price product]]
            if {$remote eq {} || [::ttrek::web::payments::quote $remote] ne $terms} {
                ::ttrek::web::payments::fail 409 "Price changed or unavailable. Review the current offer."
            }
        }
        if {[::ttrek::web::payments::quote $offer] ne $terms} {
            ::ttrek::web::payments::fail 409 "Offer changed. Review the current terms."
        }
    }
}
