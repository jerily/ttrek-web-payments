oo::define ::ttrek::web::payments::Service {
    # Encrypt an application value for just this tenant, account and field.
    method Seal {context value} {
        set aad [encoding convertto utf-8 [list web-payments $tenant {*}$context]]
        binary encode base64 -maxlen 0 [::tink::aead::encrypt $aead [encoding convertto utf-8 $value] $aad]
    }

    # Decrypt a stored field only in its original account and purpose.
    method Unseal {context value} {
        set aad [encoding convertto utf-8 [list web-payments $tenant {*}$context]]
        encoding convertfrom -profile strict utf-8 [::tink::aead::decrypt $aead [binary decode base64 -strict $value] $aad]
    }

    # Derive a tenant-specific searchable tag without exposing a Stripe identifier.
    method Tag {purpose value} {
        set digest [::tink::mac::compute $mac [encoding convertto utf-8 [list web-payments $tenant $purpose $value]]]
        # SQLite binds a Tcl byte array as a BLOB even when it contains hex digits.
        return [encoding convertfrom ascii [binary encode hex $digest]]
    }

    # Restore the customer reference in memory for a trusted server-side call.
    method OpenAccount {row} {
        if {[dict getdef $row customer ""] ne ""} {
            dict set row customer [my Unseal [list customer [dict get $row id]] [dict get $row customer]]
        }
        return $row
    }
}
