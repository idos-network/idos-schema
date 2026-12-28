-- PRIVILEGE SETTINGS

-- The engine gives the default role SELECT and CALL on every namespace. Ad-hoc SELECT is closed
-- everywhere, so a new namespace is not readable by default. Actions and extension-internal SQL
-- are not affected.
-- The per-namespace REVOKEs look redundant after the global one, but keep them. Each one stores an
-- explicit denial that survives a later "GRANT SELECT TO default"; without them that one statement
-- would open user data in main to everyone. Keep the order too: the global REVOKE deletes stored
-- denials, so it must come first.
-- Never revoke CALL on kwil_erc20_meta or the token bridges: bridge methods call kwil_erc20_meta
-- with the end user's context, so gas capture and balance checks would fail for every user.
REVOKE IF GRANTED SELECT FROM default;
REVOKE IF GRANTED SELECT ON main FROM default;
REVOKE IF GRANTED SELECT ON kwil_erc20_meta FROM default;
REVOKE IF GRANTED SELECT ON kwil_ordered_sync FROM default;


-- EXTENSION INITIALIZATION

USE IF NOT EXISTS idos AS idos;

-- Clients reach idos.* only through actions in main; actions are not affected by this.
REVOKE IF GRANTED CALL ON idos FROM default;


-- TABLES

CREATE TABLE IF NOT EXISTS users (
    id UUID PRIMARY KEY,
    recipient_encryption_public_key TEXT NOT NULL,
    encryption_password_store TEXT NOT NULL CHECK (encryption_password_store IN ('user', 'mpc', 'mm')),
    inserter TEXT NOT NULL,
    gas_allowance NUMERIC(78,0) NOT NULL DEFAULT '100000000000000000000'::NUMERIC(78,0) -- 100 * 10^18
);

-- for EVM type, address is an EIP-55 checksummed 20 byte address like 0x5ccbe82FEDE13aecdA449eCA4D4dE05E45861684, and public key is its compressed or uncompressed secp256k1 public key
-- for NEAR type, address is like alex.testnet, and public key is base58 in format ed25519:6YMr5ggaCe9AtiQNeh2spn8iff72QVHyaXvu4aKsyWuB
-- for XRPL type, address is case sensitive like rHb9CJAWyB4rj91VRWn96Dk6kG4b4dtyTh, and public key is 32-byte Ed25519 public key in hex format, prefixed by `ED`
-- for Stellar type, address is case sensitive like GCFXQ3PM5Y6V4KXQ5Y4L, and public key is 32 byte Ed25519 public key in StrKey format, starting with `G`
-- for FaceSign type, address and public key are the same, it's the ed25519 public key in hex format
-- for MM type, address and public key are the same, it's the UKYC storage token signing_public_key in base64url format

CREATE TABLE IF NOT EXISTS wallets (
    id UUID PRIMARY KEY,
    user_id UUID NOT NULL,
    address TEXT NOT NULL,
    public_key TEXT,
    wallet_type TEXT NOT NULL CHECK (wallet_type IN ('EVM', 'NEAR', 'XRPL', 'Stellar', 'FaceSign', 'MM')),
    message TEXT,
    signature TEXT,
    inserter TEXT,
    FOREIGN KEY (user_id) REFERENCES users(id) ON DELETE CASCADE
);
CREATE INDEX IF NOT EXISTS wallets_user_id ON wallets(user_id);
CREATE INDEX IF NOT EXISTS wallets_address_scan ON wallets(address, wallet_type);
CREATE INDEX IF NOT EXISTS wallets_public_key_scan ON wallets(public_key, wallet_type);

CREATE TABLE IF NOT EXISTS caller_payers (
    address TEXT CHECK (
        length(address) != 42
        OR lower(substring(address, 1, 2)) != '0x' -- Can't be an EVM-shaped address
    ),
    payer   TEXT CHECK (
        length(payer) = 42
        AND substring(payer, 1, 2) = '0x'
        AND encode(decode(substring(payer, 3, 40), 'hex'), 'hex') = lower(substring(payer, 3, 40))
    ),
    PRIMARY KEY (address, payer)
);

CREATE TABLE IF NOT EXISTS credentials (
    id UUID PRIMARY KEY,
    user_id UUID NOT NULL,
    verifiable_credential_id TEXT,
    public_notes TEXT NOT NULL,
    content TEXT,
    content_uri TEXT,
    content_size INT8 CHECK (content_size IS NULL OR content_size > 0),
    encryptor_public_key TEXT NOT NULL,
    issuer_auth_public_key TEXT NOT NULL,
    inserter_type TEXT,
    inserter_id TEXT,
    issuer_fee NUMERIC(78,0) NOT NULL DEFAULT 0,
    CHECK (content IS NOT NULL OR content_uri IS NOT NULL),
    FOREIGN KEY (user_id) REFERENCES users(id) ON DELETE CASCADE
);
CREATE INDEX IF NOT EXISTS credentials_user_id ON credentials(user_id);
-- Copies store a null verifiable_credential_id, and nulls do not collide here.
CREATE UNIQUE INDEX IF NOT EXISTS credentials_vc_id_issuer ON credentials(verifiable_credential_id, issuer_auth_public_key);
CREATE INDEX IF NOT EXISTS credentials_content_uri ON credentials(content_uri);

CREATE TABLE IF NOT EXISTS preliminary_credentials (
    id UUID PRIMARY KEY,
    user_id UUID NOT NULL,
    original_id UUID,
    original_content_uri TEXT,
    original_content_size INT8 CHECK (original_content_size IS NULL OR original_content_size > 0),
    original_encryptor_public_key TEXT,
    copy_id UUID,
    copy_content_uri TEXT,
    copy_content_size INT8 CHECK (copy_content_size IS NULL OR copy_content_size > 0),
    copy_encryptor_public_key TEXT,
    verifiable_credential_id TEXT,
    content_hash TEXT,
    public_notes TEXT,
    issuer_auth_public_key TEXT NOT NULL,
    grantee_wallet_identifier TEXT,
    locked_until INT8,
    original_id_for_copy UUID, -- it is needed for share_credential action
    inserter_type TEXT NOT NULL,
    inserter_id TEXT NOT NULL,
    created_at INT NOT NULL,
    FOREIGN KEY (user_id) REFERENCES users(id) ON DELETE CASCADE
);
CREATE INDEX IF NOT EXISTS preliminary_credentials_user_id ON preliminary_credentials(user_id);
CREATE INDEX IF NOT EXISTS preliminary_credentials_original_id_copy_id ON preliminary_credentials(original_id, copy_id);
CREATE INDEX IF NOT EXISTS preliminary_credentials_copy_id ON preliminary_credentials(copy_id);
CREATE INDEX IF NOT EXISTS preliminary_credentials_original_content_uri ON preliminary_credentials(original_content_uri);
CREATE INDEX IF NOT EXISTS preliminary_credentials_copy_content_uri ON preliminary_credentials(copy_content_uri);
CREATE INDEX IF NOT EXISTS preliminary_credentials_created_at ON preliminary_credentials(created_at);

CREATE TABLE IF NOT EXISTS shared_credentials (
    original_id UUID NOT NULL,
    copy_id UUID NOT NULL,
    PRIMARY KEY (original_id, copy_id),
    FOREIGN KEY (original_id) REFERENCES credentials(id) ON DELETE CASCADE,
    FOREIGN KEY (copy_id) REFERENCES credentials(id) ON DELETE CASCADE
);
CREATE INDEX IF NOT EXISTS shared_credentials_copy_id ON shared_credentials(copy_id);

CREATE TABLE IF NOT EXISTS credential_deletion_requests (
    credential_id UUID PRIMARY KEY,
    content_uri TEXT NOT NULL,
    content_size INT8,
    requested_by_wallet_identifier TEXT NOT NULL,
    created_at INT NOT NULL,
    FOREIGN KEY (credential_id) REFERENCES credentials(id) ON DELETE CASCADE
);
CREATE INDEX IF NOT EXISTS credential_deletion_requests_content_uri ON credential_deletion_requests(content_uri);
CREATE INDEX IF NOT EXISTS credential_deletion_requests_created_at ON credential_deletion_requests(created_at);

CREATE TABLE IF NOT EXISTS user_attributes (
    id UUID PRIMARY KEY,
    user_id UUID NOT NULL,
    attribute_key TEXT NOT NULL,
    value TEXT NOT NULL,
    inserter TEXT,
    FOREIGN KEY (user_id) REFERENCES users(id) ON DELETE CASCADE
);
CREATE INDEX IF NOT EXISTS user_attributes_user_id ON user_attributes(user_id);

CREATE TABLE IF NOT EXISTS shared_user_attributes (
    original_id UUID NOT NULL,
    copy_id UUID NOT NULL,
    PRIMARY KEY (original_id, copy_id),
    FOREIGN KEY (original_id) REFERENCES user_attributes(id) ON DELETE CASCADE,
    FOREIGN KEY (copy_id) REFERENCES user_attributes(id) ON DELETE CASCADE
);
CREATE INDEX IF NOT EXISTS shared_user_attributes_copy_id ON shared_user_attributes(copy_id);

CREATE TABLE IF NOT EXISTS inserters (
    id UUID PRIMARY KEY,
    name TEXT UNIQUE NOT NULL
);

CREATE TABLE IF NOT EXISTS delegates (
    address TEXT PRIMARY KEY, -- identifier of a caller, for ed25519 it is a hex encoded public key
    inserter_id UUID NOT NULL,
    FOREIGN KEY (inserter_id) REFERENCES inserters(id) ON DELETE CASCADE
);

CREATE TABLE IF NOT EXISTS gateways (
    address TEXT PRIMARY KEY -- identifier of a gateway caller
);

-- An MM operator is an inserter listed here. Its delegates create and manage MM users
-- (users with an MM wallet) through the *_as_mm_operator actions.
CREATE TABLE IF NOT EXISTS mm_operators (
    inserter_id UUID PRIMARY KEY,
    FOREIGN KEY (inserter_id) REFERENCES inserters(id) ON DELETE CASCADE
);

-- A row freezes an MM user until the gateway deletes the user (data wipe).
CREATE TABLE IF NOT EXISTS mm_user_wipe_requests (
    user_id UUID PRIMARY KEY,
    requested_by TEXT NOT NULL, -- MM operator inserter id
    created_at INT NOT NULL,    -- @block_timestamp
    FOREIGN KEY (user_id) REFERENCES users(id) ON DELETE CASCADE
);

CREATE TABLE IF NOT EXISTS consumed_write_grants (
    id UUID PRIMARY KEY,
    owner_wallet_identifier TEXT NOT NULL, -- user wallet/pk
    grantee_wallet_identifier TEXT NOT NULL, -- grantee wallet/pk
    issuer_public_key TEXT NOT NULL,
    original_credential_id UUID,
    copy_credential_id UUID,
    access_grant_timelock TEXT,
    not_usable_before TEXT,
    not_usable_after TEXT
);

CREATE TABLE IF NOT EXISTS access_grants (
    id UUID PRIMARY KEY,
    ag_owner_user_id UUID NOT NULL,
    ag_grantee_wallet_identifier TEXT NOT NULL,
    data_id UUID NOT NULL,
    locked_until INT8 NOT NULL DEFAULT 0,
    content_hash TEXT,
    height int NOT NULL,
    inserter_type TEXT NOT NULL,
    inserter_id TEXT NOT NULL,
    FOREIGN KEY (ag_owner_user_id) REFERENCES users(id) ON DELETE CASCADE
);
CREATE INDEX IF NOT EXISTS ag_data_id ON access_grants(data_id);
CREATE INDEX IF NOT EXISTS ag_grantee_content_hash ON access_grants(ag_grantee_wallet_identifier, content_hash);
CREATE INDEX IF NOT EXISTS ag_owner_user_id ON access_grants(ag_owner_user_id);

-- INSERTER AND DELEGATE ACTIONS

-- @generator.description "Add inserter as owner"
-- @generator.ignore
CREATE OR REPLACE ACTION add_inserter_as_owner($id UUID, $name TEXT) OWNER PUBLIC {
    INSERT INTO inserters (id, name) VALUES ($id, $name);
};

-- @generator.description "Delete inserter as owner"
-- @generator.ignore
CREATE OR REPLACE ACTION delete_inserter_as_owner($id UUID) OWNER PUBLIC {
    DELETE FROM inserters WHERE id = $id;
};

-- @generator.description "Add a delegate as owner"
-- @generator.ignore
CREATE OR REPLACE ACTION add_delegate_as_owner($address TEXT, $inserter_id UUID) OWNER PUBLIC {
  INSERT INTO delegates (address, inserter_id) VALUES (lower($address), $inserter_id);
};

-- @generator.description "Delete a delegate from idOS"
-- @generator.ignore
CREATE OR REPLACE ACTION delete_delegate_as_owner($address TEXT) OWNER PUBLIC {
  DELETE FROM delegates WHERE address=$address;
};

-- users.inserter and wallets.inserter hold the inserter name.
CREATE OR REPLACE ACTION get_inserter_name($inserter_id UUID) PRIVATE VIEW RETURNS (name TEXT) {
    for $row in SELECT name FROM inserters WHERE id = $inserter_id {
        return $row.name;
    }
    return null;
};


-- GATEWAY ACTIONS

-- @generator.description "Add a gateway as owner"
-- @generator.ignore
CREATE OR REPLACE ACTION add_gateway_as_owner($address TEXT) OWNER PUBLIC {
    INSERT INTO gateways (address) VALUES (lower($address));
};

-- @generator.description "Delete a gateway as owner"
-- @generator.ignore
CREATE OR REPLACE ACTION delete_gateway_as_owner($address TEXT) OWNER PUBLIC {
    DELETE FROM gateways WHERE address = lower($address);
};

-- @generator.description "Register an inserter as an MM operator"
-- @generator.ignore
CREATE OR REPLACE ACTION add_mm_operator_as_owner($inserter_id UUID) OWNER PUBLIC {
    INSERT INTO mm_operators (inserter_id) VALUES ($inserter_id);
};

-- @generator.description "Remove an inserter from the MM operators"
-- @generator.ignore
CREATE OR REPLACE ACTION delete_mm_operator_as_owner($inserter_id UUID) OWNER PUBLIC {
    DELETE FROM mm_operators WHERE inserter_id = $inserter_id;
};

CREATE OR REPLACE ACTION gateway_or_error() PRIVATE VIEW {
    for $row in SELECT 1 FROM gateways WHERE address = @caller {
        return;
    }
    error('Unauthorized gateway');
};

CREATE OR REPLACE ACTION get_inserter() PRIVATE VIEW RETURNS (name TEXT) {
    for $row in SELECT inserters.name FROM inserters INNER JOIN delegates ON inserters.id = delegates.inserter_id WHERE delegates.address = @caller {
        return $row.name;
    }
    error('Unauthorized inserter');
};

CREATE OR REPLACE ACTION get_inserter_or_null() PRIVATE VIEW RETURNS (name TEXT) {
    for $row in SELECT inserters.name FROM inserters INNER JOIN delegates ON inserters.id = delegates.inserter_id WHERE delegates.address = @caller {
        return $row.name;
    }
    return null;
};

-- Normalize external EVM identifiers once, before comparing indexed wallet columns.
-- Other wallet identifiers retain their case. @caller is already canonical.
CREATE OR REPLACE ACTION normalize_wallet_identifier($identifier TEXT) PRIVATE VIEW RETURNS (identifier TEXT) {
    if is_evm_address($identifier) {
        return idos.eip55($identifier);
    }
    return $identifier;
};

CREATE OR REPLACE ACTION caller_user_id() PRIVATE VIEW RETURNS (user_id UUID) {
    return wallet_user_id(@caller);
};

CREATE OR REPLACE ACTION wallet_user_id($wallet TEXT) PRIVATE VIEW RETURNS (user_id UUID) {
    for $row in SELECT DISTINCT user_id FROM wallets
        WHERE (address = $wallet    AND wallet_type IN ('EVM', 'XRPL', 'Stellar'))
           OR (public_key = $wallet AND wallet_type IN ('NEAR', 'FaceSign', 'MM')) {
        return $row.user_id;
    }
    return null;
};


-- MM OPERATOR HELPERS

-- The MM operator (its inserter id, the stable identifier) for a delegate key, or null.
-- Delegates are keys that can be rotated; they are stored lowercased (add_delegate_as_owner).
CREATE OR REPLACE ACTION get_mm_operator_for($wallet TEXT) PRIVATE VIEW RETURNS (inserter_id UUID) {
    for $row in SELECT d.inserter_id FROM delegates AS d
        INNER JOIN mm_operators AS o ON o.inserter_id = d.inserter_id
        WHERE d.address = lower($wallet) {
        return $row.inserter_id;
    }
    return null;
};

CREATE OR REPLACE ACTION get_mm_operator() PRIVATE VIEW RETURNS (inserter_id UUID) {
    $inserter_id := get_mm_operator_for(@caller);
    if $inserter_id is null {
        error('Unauthorized MM operator');
    }
    return $inserter_id;
};

-- An MM user is a user with an MM wallet. Its public key is the UKYC storage token's
-- signing_public_key.
CREATE OR REPLACE ACTION mm_user_public_key($user_id UUID) PRIVATE VIEW RETURNS (public_key TEXT) {
    for $row in SELECT public_key FROM wallets WHERE user_id = $user_id AND wallet_type = 'MM' {
        return $row.public_key;
    }
    return null;
};

CREATE OR REPLACE ACTION mm_user_id($mm_public_key TEXT) PRIVATE VIEW RETURNS (user_id UUID) {
    for $row in SELECT user_id FROM wallets WHERE public_key = $mm_public_key AND wallet_type = 'MM' {
        return $row.user_id;
    }
    return null;
};

CREATE OR REPLACE ACTION is_mm_user($user_id UUID) PRIVATE VIEW RETURNS (is_mm_user BOOL) {
    for $row in SELECT 1 FROM wallets WHERE user_id = $user_id AND wallet_type = 'MM' {
        return true;
    }
    return false;
};

CREATE OR REPLACE ACTION assert_not_mm_user($user_id UUID) PRIVATE VIEW {
    if is_mm_user($user_id) {
        error('the user is managed by an MM operator');
    }
};

-- An MM operator manages the MM users it created (users.inserter = the operator's name).
CREATE OR REPLACE ACTION mm_operator_manages($operator_id UUID, $user_id UUID) PRIVATE VIEW RETURNS (manages BOOL) {
    for $row in SELECT 1 FROM users AS u
        INNER JOIN inserters AS i ON i.name = u.inserter
        WHERE u.id = $user_id AND i.id = $operator_id {
        return is_mm_user($user_id);
    }
    return false;
};

CREATE OR REPLACE ACTION assert_mm_operator_manages($operator_id UUID, $user_id UUID) PRIVATE VIEW {
    if !mm_operator_manages($operator_id, $user_id) {
        error('the user is not managed by this MM operator');
    }
};

CREATE OR REPLACE ACTION mm_user_frozen($user_id UUID) PRIVATE VIEW RETURNS (frozen BOOL) {
    for $row in SELECT 1 FROM mm_user_wipe_requests WHERE user_id = $user_id {
        return true;
    }
    return false;
};

CREATE OR REPLACE ACTION is_ukyc_content_uri($uri TEXT) PRIVATE VIEW RETURNS (is_ukyc BOOL) {
    if $uri is null {
        return false;
    }
    return substring($uri, 1, 7) = 'ukyc://';
};

-- The UKYC storage of a user: the storage id of any of their ukyc:// content URIs, in
-- credentials or pending preliminary credentials. Null when they have none yet; the first
-- credential defines it. All of a user's ukyc:// URIs share one storage id (enforced by
-- create_preliminary_credential_as_mm_operator).
CREATE OR REPLACE ACTION mm_user_storage_id($user_id UUID) PRIVATE VIEW RETURNS (storage_id TEXT) {
    for $row in SELECT content_uri FROM credentials
        WHERE user_id = $user_id AND substring(content_uri, 1, 7) = 'ukyc://'
        ORDER BY id LIMIT 1 {
        return idos.ukyc_storage_id($row.content_uri);
    }
    for $row in SELECT original_content_uri FROM preliminary_credentials
        WHERE user_id = $user_id AND substring(original_content_uri, 1, 7) = 'ukyc://'
        ORDER BY id LIMIT 1 {
        return idos.ukyc_storage_id($row.original_content_uri);
    }
    for $row in SELECT copy_content_uri FROM preliminary_credentials
        WHERE user_id = $user_id AND substring(copy_content_uri, 1, 7) = 'ukyc://'
        ORDER BY id LIMIT 1 {
        return idos.ukyc_storage_id($row.copy_content_uri);
    }
    return null;
};

-- Note: in actions, AND / OR return null when either side is null (no SQL three-valued
-- logic), so null checks are separate ifs, not "x is null OR x != y".

-- A storage token is only accepted for the MM user whose MM wallet signed it.
CREATE OR REPLACE ACTION assert_storage_token_user($user_id UUID, $token_public_key TEXT) PRIVATE VIEW {
    $mm_public_key := mm_user_public_key($user_id);
    if $mm_public_key is null {
        error('storage token does not belong to the user');
    }
    if $token_public_key is null {
        error('storage token does not belong to the user');
    }
    if $mm_public_key != $token_public_key {
        error('storage token does not belong to the user');
    }
};

-- A storage token must be for the user's storage, once the user has one.
CREATE OR REPLACE ACTION assert_storage_token_storage($user_id UUID, $token_storage_id TEXT) PRIVATE VIEW {
    if !mm_user_storage_matches($user_id, $token_storage_id) {
        error('storage token does not match the user storage');
    }
};

-- True when the user has no storage yet or $storage_id is it.
CREATE OR REPLACE ACTION mm_user_storage_matches($user_id UUID, $storage_id TEXT) PRIVATE VIEW RETURNS (matches BOOL) {
    $user_storage_id := mm_user_storage_id($user_id);
    if $user_storage_id is null {
        return true;
    }
    if $storage_id is null {
        return false;
    }
    return $user_storage_id = $storage_id;
};

-- True when $uri is a ukyc:// URI in $storage_id (false for nulls and other schemes).
CREATE OR REPLACE ACTION ukyc_uri_in_storage($uri TEXT, $storage_id TEXT) PRIVATE VIEW RETURNS (matches BOOL) {
    if !is_ukyc_content_uri($uri) {
        return false;
    }
    if $storage_id is null {
        return false;
    }
    return idos.ukyc_storage_id($uri) = $storage_id;
};

-- True when $mm_public_key is the user's MM wallet public key (false for nulls).
CREATE OR REPLACE ACTION mm_public_key_matches($user_id UUID, $mm_public_key TEXT) PRIVATE VIEW RETURNS (matches BOOL) {
    if $mm_public_key is null {
        return false;
    }
    $user_mm_public_key := mm_user_public_key($user_id);
    if $user_mm_public_key is null {
        return false;
    }
    return $user_mm_public_key = $mm_public_key;
};


-- USER ACTIONS

-- @generator.description "Add a user to idOS"
CREATE OR REPLACE ACTION add_user_as_inserter($id UUID, $recipient_encryption_public_key TEXT, $encryption_password_store TEXT) PUBLIC {
    capture_gas(gas_capture_amount());

    $inserter := get_inserter();
    if $encryption_password_store = 'mm' {
        error('MM users can only be created by an MM operator');
    }
    INSERT INTO users (id, recipient_encryption_public_key, encryption_password_store, inserter)
        VALUES ($id, $recipient_encryption_public_key, $encryption_password_store, $inserter);
};

-- @generator.description "Update user's encryption key and password store in idOS as inserter (profile creator)"
CREATE OR REPLACE ACTION update_user_pub_key_as_inserter($id UUID, $recipient_encryption_public_key TEXT, $encryption_password_store TEXT) PUBLIC {
    capture_gas(gas_capture_amount());

    $inserter := get_inserter();
    $owned := false;
    for $row in SELECT 1 FROM users WHERE id = $id AND inserter = $inserter {
        $owned := true;
    }
    if !$owned {
        error('forbidden: the user was not created by the inserter');
    }

    assert_not_mm_user($id);
    if $encryption_password_store = 'mm' {
        error('the mm password store is only for MM users, which an MM operator manages');
    }

    UPDATE users SET recipient_encryption_public_key=$recipient_encryption_public_key, encryption_password_store=$encryption_password_store
        WHERE id = $id AND inserter = $inserter;
};

-- @generator.returnRequired
CREATE OR REPLACE ACTION get_user() PUBLIC VIEW RETURNS (id UUID, recipient_encryption_public_key TEXT, encryption_password_store TEXT) {
    $caller_user_id := caller_user_id();
    for $row in SELECT id, recipient_encryption_public_key, encryption_password_store FROM users
        WHERE id = $caller_user_id {
        return $row.id, $row.recipient_encryption_public_key, $row.encryption_password_store;
    }
};

CREATE OR REPLACE ACTION get_user_as_inserter($id UUID) PUBLIC VIEW RETURNS (
    id UUID,
    recipient_encryption_public_key TEXT,
    encryption_password_store TEXT,
    inserter TEXT
) {
    get_inserter();
    for $row in SELECT * FROM users WHERE id = $id {
        return $row.id, $row.recipient_encryption_public_key, $row.encryption_password_store, $row.inserter;
    }
};


-- WALLET ACTIONS

-- @generator.description "Add a wallet to idOS by inserter (profile creator)"
-- @generator.paramOptional "public_key"
CREATE OR REPLACE ACTION upsert_wallet_as_inserter(
    $id UUID,
    $user_id UUID,
    $address TEXT,
    $public_key TEXT,
    $wallet_type TEXT,
    $not_before TEXT,
    $not_after TEXT,
    $signature TEXT
) PUBLIC {
    capture_gas(gas_capture_amount());

    if $wallet_type = 'MM' {
        error('MM wallets can only be created by an MM operator');
    }
    assert_not_mm_user($user_id);

    if $wallet_type != 'EVM' AND $wallet_type != 'NEAR' AND $wallet_type != 'XRPL' AND $wallet_type != 'Stellar' AND $wallet_type != 'FaceSign' {
        error('unsupported wallet type');
    }

    if $wallet_type = 'EVM' {
        $address := idos.eip55($address);
    }

    if $wallet_type = 'EVM' OR $wallet_type = 'XRPL' OR $wallet_type = 'Stellar' {
        for $row_address in SELECT 1 FROM wallets WHERE id != $id
            AND wallet_type IN ('EVM', 'XRPL', 'Stellar') AND address = $address {
                error('wallet address already exists in idos');
        }
    }

    if $wallet_type = 'NEAR' OR $wallet_type = 'XRPL' OR $wallet_type = 'Stellar' OR $wallet_type = 'FaceSign' {
        if $public_key is null {
            error('wallet require a public_key to be given');
        }

        -- Existing MM wallets count too: a key can't be both an MM wallet and another wallet.
        for $row_public_key in SELECT 1 FROM wallets WHERE id != $id AND wallet_type IN ('NEAR', 'Stellar', 'XRPL', 'FaceSign', 'MM') AND public_key = $public_key {
            error('wallet public key already exists in idos');
        }
    }

    if !idos.validate_not_usable_times($not_before, $not_after) {
        error('not_before must be before not_after');
    }

    if parse_unix_timestamp($not_before, 'YYYY-MM-DD"T"HH24:MI:SS"Z"')::int > (@block_timestamp + 65)
            OR @block_timestamp > parse_unix_timestamp($not_after, 'YYYY-MM-DD"T"HH24:MI:SS"Z"')::int {
        error('this wallet proof can only be used after not_before and before not_after');
    }

    if !idos.verify_add_wallet($address, $public_key, $wallet_type, $user_id::TEXT, $not_before, $not_after, $signature) {
        error('wallet is invalid');
    }

    $message := idos.add_wallet_message($address, $wallet_type, $user_id::TEXT, $not_before, $not_after);

    for $existing in SELECT user_id FROM wallets WHERE id = $id {
        if $existing.user_id != $user_id {
            error('cannot change user_id of an existing wallet');
        }
    }

    $inserter := get_inserter();
    INSERT INTO wallets (id, user_id, address, public_key, wallet_type, message, signature, inserter)
    VALUES ($id, $user_id, $address, $public_key, $wallet_type, $message, $signature, $inserter)
    ON CONFLICT(id) DO UPDATE
    SET user_id=$user_id, address=$address, public_key=$public_key, wallet_type=$wallet_type, message=$message, signature=$signature, inserter=$inserter;
};

-- @generator.description "Construct canonical add-wallet message"
-- @generator.returnRequired
CREATE OR REPLACE ACTION add_wallet_message(
    $address TEXT,
    $wallet_type TEXT,
    $user_id UUID,
    $not_before TEXT,
    $not_after TEXT
) PUBLIC VIEW returns (message TEXT) {
    if $wallet_type != 'EVM' AND $wallet_type != 'NEAR' AND $wallet_type != 'XRPL' AND $wallet_type != 'Stellar' AND $wallet_type != 'FaceSign' {
        error('unsupported wallet type');
    }

    if !idos.validate_not_usable_times($not_before, $not_after) {
        error('not_before must be before not_after');
    }

    return idos.add_wallet_message(
        $address,
        $wallet_type,
        $user_id::TEXT,
        $not_before,
        $not_after
    );
};

-- @generator.paramOptional "public_key"
-- @generator.description "Add a wallet to idOS"
CREATE OR REPLACE ACTION add_wallet(
    $id UUID,
    $address TEXT,
    $public_key TEXT,
    $wallet_type TEXT,
    $not_before TEXT,
    $not_after TEXT,
    $signature TEXT
) PUBLIC {
    capture_gas(gas_capture_amount());

    if $wallet_type != 'EVM' AND $wallet_type != 'NEAR' AND $wallet_type != 'XRPL' AND $wallet_type != 'Stellar' AND $wallet_type != 'FaceSign' {
        error('unsupported wallet type');
    }

    if $wallet_type = 'EVM' {
        $address := idos.eip55($address);
    }

    if $wallet_type = 'EVM' OR $wallet_type = 'XRPL' OR $wallet_type = 'Stellar' {
        for $row_address in SELECT 1 FROM wallets WHERE id != $id
            AND wallet_type IN ('EVM', 'XRPL', 'Stellar') AND address = $address {
                error('wallet address already exists in idos');
        }
    }

    if $wallet_type = 'NEAR' OR $wallet_type = 'XRPL' OR $wallet_type = 'Stellar' OR $wallet_type = 'FaceSign' {
        if $public_key is null {
            error('wallet require a public_key to be given');
        }

        for $row_public_key in SELECT 1 FROM wallets WHERE id != $id AND wallet_type IN ('NEAR', 'Stellar', 'XRPL', 'FaceSign', 'MM') AND public_key = $public_key {
            error('wallet public key already exists in idos');
        }
    }

    if !idos.validate_not_usable_times($not_before, $not_after) {
        error('not_before must be before not_after');
    }

    if parse_unix_timestamp($not_before, 'YYYY-MM-DD"T"HH24:MI:SS"Z"')::int > (@block_timestamp + 65)
            OR @block_timestamp > parse_unix_timestamp($not_after, 'YYYY-MM-DD"T"HH24:MI:SS"Z"')::int {
        error('this wallet proof can only be used after not_before and before not_after');
    }

    $caller_user_id := caller_user_id();
    if $caller_user_id is null {
        error('caller has no user profile');
    }

    if !idos.verify_add_wallet($address, $public_key, $wallet_type, $caller_user_id::TEXT, $not_before, $not_after, $signature) {
        error('wallet is invalid');
    }

    $message := idos.add_wallet_message($address, $wallet_type, $caller_user_id::TEXT, $not_before, $not_after);

    INSERT INTO wallets (id, user_id, address, public_key, wallet_type, message, signature)
    VALUES (
        $id,
        $caller_user_id,
        $address,
        CASE
            WHEN $public_key = '' THEN NULL
            ELSE $public_key
        END,
        $wallet_type,
        $message,
        $signature
    );
};

-- @generator.returnOptional "public_key", "inserter", "message"
CREATE OR REPLACE ACTION get_wallets() PUBLIC VIEW RETURNS table (
    id UUID,
    user_id UUID,
    address TEXT,
    public_key TEXT,
    wallet_type TEXT,
    message TEXT,
    signature TEXT,
    inserter TEXT
) {
    $caller_user_id := caller_user_id();
    return SELECT id, user_id, address, public_key, wallet_type, message, signature, inserter
        FROM wallets
        WHERE user_id = $caller_user_id;
};

-- @generator.description "Remove a wallet from idOS"
CREATE OR REPLACE ACTION remove_wallet($id UUID) PUBLIC {
    capture_gas(gas_capture_amount());

    $caller_user_id := caller_user_id();
    for $row in SELECT id FROM wallets
        WHERE id = $id
        AND user_id = $caller_user_id
        AND (
            (wallet_type IN ('EVM', 'XRPL', 'Stellar') AND address = @caller)
            OR (wallet_type IN ('NEAR', 'FaceSign', 'MM') AND public_key = @caller)
        ) {
        error('You can not delete a wallet you are connected with. To delete this wallet you have to connect other wallet.');
    }

    -- A user may have an MM wallet next to others (created before MM operators). Without it
    -- the user is no longer an MM user, and its ukyc:// credentials could never be wiped.
    for $mm_row in SELECT 1 FROM wallets WHERE id = $id AND user_id = $caller_user_id AND wallet_type = 'MM' {
        error('MM wallets can only be removed by a full user data wipe');
    }

    DELETE FROM wallets
    WHERE id=$id AND user_id=$caller_user_id;
};


-- CREDENTIAL ACTIONS

-- @generator.description "Canonical broader-signature message for a credential"
-- @generator.returnRequired
CREATE OR REPLACE ACTION credential_broader_message(
    $public_notes_signature TEXT,
    $content_uri TEXT,
    $recipient_wallet TEXT
) PUBLIC VIEW RETURNS (message TEXT) {
    return idos.credential_broader_message($public_notes_signature, $content_uri, $recipient_wallet);
};

-- @generator.description "Create a new preliminary credential"
CREATE OR REPLACE ACTION create_preliminary_credential (
    $request_id UUID,
    $credential_id UUID,
    $issuer_auth_public_key TEXT,
    $encryptor_public_key TEXT,
    $content_uri TEXT,
    $content_size INT8,
    $content_hash TEXT,
    $public_notes TEXT,
    $public_notes_signature TEXT,
    $broader_signature TEXT
) PUBLIC {
    capture_gas(gas_capture_amount());

    -- Refused for MM users, also when signed in with another wallet: their MM operator stages
    -- their credentials (create_preliminary_credential_as_mm_operator), with their storage token.
    assert_not_mm_user(caller_user_id());

    if credential_id_in_use($credential_id) {
        error('credential id already in use or reserved in a pending preliminary');
    }

    if $content_size is null OR $content_size <= 0 {
        error('content size must be positive');
    }

    $content_uri_valid = idos.validate_content_uri($content_uri);
    if !$content_uri_valid {
        error('invalid content uri');
    }

    $caller_user_id := caller_user_id();
    assert_content_uri_for_user($caller_user_id, $content_uri);

    if content_uri_in_use($content_uri) {
        error('content uri already in use');
    }

    $result = idos.assert_credential_signatures($issuer_auth_public_key, $public_notes, $public_notes_signature, $content_uri, $broader_signature, @caller);
    if !$result {
        error('signature is wrong');
    }

    $verifiable_credential_id = idos.get_verifiable_credential_id($public_notes);

    INSERT INTO preliminary_credentials (
        id,
        user_id,
        original_id,
        original_content_uri,
        original_content_size,
        original_encryptor_public_key,
        verifiable_credential_id,
        content_hash,
        public_notes,
        issuer_auth_public_key,
        inserter_type,
        inserter_id,
        created_at
    )
    VALUES (
        $request_id,
        $caller_user_id,
        $credential_id,
        $content_uri,
        $content_size,
        $encryptor_public_key,
        CASE WHEN $verifiable_credential_id = '' THEN NULL ELSE $verifiable_credential_id END,
        $content_hash,
        $public_notes,
        $issuer_auth_public_key,
        'user',
        @caller,
        @block_timestamp
    );
};

-- @generator.returnOptional "content_uri", "content_size", "original_id", "inserter_type", "inserter_id"
CREATE OR REPLACE ACTION get_credentials() PUBLIC VIEW RETURNS table (
    id UUID,
    user_id UUID,
    public_notes TEXT,
    content_uri TEXT,
    content_size INT8,
    issuer_auth_public_key TEXT,
    inserter_type TEXT,
    inserter_id TEXT,
    original_id UUID
) {
    $caller_user_id := caller_user_id();
    return SELECT DISTINCT c.id, c.user_id, c.public_notes, c.content_uri, c.content_size, c.issuer_auth_public_key, c.inserter_type, c.inserter_id, sc.original_id
        FROM credentials AS c
        LEFT JOIN shared_credentials AS sc ON c.id = sc.copy_id
        WHERE c.user_id = $caller_user_id;
};

-- @generator.paramOptional "original_issuer_auth_public_key"
-- @generator.returnOptional "original_id", "inserter_type", "inserter_id"
CREATE OR REPLACE ACTION get_credentials_shared_by_user($user_id UUID, $original_issuer_auth_public_key TEXT) PUBLIC VIEW RETURNS table (
    id UUID,
    user_id UUID,
    public_notes TEXT,
    encryptor_public_key TEXT,
    issuer_auth_public_key TEXT,
    inserter_type TEXT,
    inserter_id TEXT,
    original_id UUID) {
    if $original_issuer_auth_public_key is null {
      return SELECT DISTINCT c.id, c.user_id, oc.public_notes, c.encryptor_public_key, c.issuer_auth_public_key, c.inserter_type, c.inserter_id, sc.original_id AS original_id
          FROM credentials AS c
          INNER JOIN access_grants as ag ON c.id = ag.data_id
          INNER JOIN shared_credentials AS sc ON c.id = sc.copy_id
          INNER JOIN credentials as oc ON oc.id = sc.original_id
          WHERE c.user_id = $user_id
              AND ag.ag_grantee_wallet_identifier = @caller;
    } else {
        return SELECT DISTINCT c.id, c.user_id, oc.public_notes, c.encryptor_public_key, c.issuer_auth_public_key, c.inserter_type, c.inserter_id, sc.original_id AS original_id
          FROM credentials AS c
          INNER JOIN access_grants as ag ON c.id = ag.data_id
          INNER JOIN shared_credentials AS sc ON c.id = sc.copy_id
          INNER JOIN credentials as oc ON oc.id = sc.original_id
          WHERE c.user_id = $user_id
            AND oc.issuer_auth_public_key = $original_issuer_auth_public_key
            AND ag.ag_grantee_wallet_identifier = @caller;
    }
};


-- Be aware that @caller here is ed25519 public key, hex encoded.
-- All other @caller in the schema are either secp256k1 or nep413
-- This action can't be called by kwil-cli (as kwil-cli uses secp256k1 only)
-- @generator.description "Edit public notes in a credential as issuer"
CREATE OR REPLACE ACTION edit_public_notes_as_issuer($public_notes_id TEXT, $public_notes TEXT) PUBLIC {
    capture_gas(gas_capture_amount());

    $verifiable_credential_id = idos.get_verifiable_credential_id($public_notes);
    if $verifiable_credential_id = '' {
        $verifiable_credential_id := $public_notes_id;
    }

    UPDATE credentials SET
        public_notes = $public_notes,
        verifiable_credential_id = $verifiable_credential_id
    WHERE issuer_auth_public_key = @caller
        AND verifiable_credential_id = $public_notes_id;
};

-- @generator.description "Remove a credential from your idOS profile"
CREATE OR REPLACE ACTION remove_credential($id UUID) PUBLIC {
    capture_gas(gas_capture_amount());

    if !credential_belongs_to_caller($id) {
        error('the credential does not belong to the caller');
    }

    if credential_is_ukyc($id) {
        error('ukyc credentials can only be removed by a full data wipe');
    }

    if has_locked_access_grants($id) {
        error('there are locked access grants for this credential');
    }

    -- Already requested: succeed so the client can retry the blob DELETE.
    -- A second insert is impossible (credential_id is the primary key).
    if credential_deletion_requested($id) {
        return;
    }

    $content_uri TEXT;
    $content_size INT8;
    for $row in SELECT content_uri, content_size FROM credentials WHERE id = $id {
        $content_uri := $row.content_uri;
        $content_size := $row.content_size;
        break;
    }

    -- Legacy inline credentials (no blob): delete immediately.
    if $content_uri is null {
        $caller_user_id := caller_user_id();
        DELETE FROM credentials
        WHERE id=$id
        AND user_id=$caller_user_id;

        DELETE FROM access_grants WHERE data_id = $id;
        return;
    }

    -- Blob-backed: record intent; credential stays live until gateway finalizes.
    INSERT INTO credential_deletion_requests (
        credential_id,
        content_uri,
        content_size,
        requested_by_wallet_identifier,
        created_at
    ) VALUES (
        $id,
        $content_uri,
        $content_size,
        @caller,
        @block_timestamp
    );
};

-- @generator.description "Rescind a shared credential as a grantee"
CREATE OR REPLACE ACTION rescind_shared_credential($credential_id UUID) PUBLIC {
    capture_gas(gas_capture_amount());

    $credential_found := false;
    for $row in SELECT 1 FROM credentials AS c
        INNER JOIN access_grants AS ag ON c.id = ag.data_id
        INNER JOIN shared_credentials AS sc ON c.id = sc.copy_id
        INNER JOIN credentials AS oc ON oc.id = sc.original_id
            WHERE c.id = $credential_id AND ag_grantee_wallet_identifier = @caller LIMIT 1 {
        $credential_found := true;
        break;
    }
    if !$credential_found {
        error('can not find the credential shared to you');
    }

    -- Already requested: succeed so the client can retry the blob DELETE.
    if credential_deletion_requested($credential_id) {
        return;
    }

    $content_uri TEXT;
    $content_size INT8;
    for $row in SELECT content_uri, content_size FROM credentials WHERE id = $credential_id {
        $content_uri := $row.content_uri;
        $content_size := $row.content_size;
        break;
    }

    -- Legacy inline credentials (no blob): delete immediately.
    if $content_uri is null {
        DELETE FROM credentials WHERE id = $credential_id;
        DELETE FROM access_grants WHERE data_id = $credential_id;
        return;
    }

    INSERT INTO credential_deletion_requests (
        credential_id,
        content_uri,
        content_size,
        requested_by_wallet_identifier,
        created_at
    ) VALUES (
        $credential_id,
        $content_uri,
        $content_size,
        @caller,
        @block_timestamp
    );
};

-- @generator.description "Share a credential with creating AG"
CREATE OR REPLACE ACTION share_preliminary_credential (
    $request_id UUID,
    $copy_id UUID,
    $original_id UUID,
    $public_notes TEXT,
    $public_notes_signature TEXT,
    $broader_signature TEXT,
    $content_uri TEXT,
    $content_size INT8,
    $content_hash TEXT,
    $encryptor_public_key TEXT,
    $issuer_auth_public_key TEXT,
    $grantee_wallet_identifier TEXT,
    $locked_until INT8
) PUBLIC {
    capture_gas(gas_capture_amount());

    -- Refused for MM users, also when signed in with another wallet: their credentials can't be shared.
    assert_not_mm_user(caller_user_id());

    if !credential_belongs_to_caller($original_id) {
        error('original credential does not belong to the caller');
    }

    if credential_is_ukyc($original_id) {
        error('ukyc credentials cannot be shared');
    }

    if credential_deletion_requested($original_id) {
        error('credential deletion already requested');
    }

    if credential_id_in_use($copy_id) {
        error('copy credential id already in use or reserved in a pending preliminary');
    }

    if $content_size is null OR $content_size <= 0 {
        error('content size must be positive');
    }

    $content_uri_valid = idos.validate_content_uri($content_uri);
    if !$content_uri_valid {
        error('invalid content uri');
    }

    $caller_user_id := caller_user_id();
    assert_content_uri_for_user($caller_user_id, $content_uri);

    if content_uri_in_use($content_uri) {
        error('content uri already in use');
    }

    if $public_notes != '' {
        error('shared credentials cannot have public_notes, it must be an empty string');
    }

    $result = idos.assert_credential_signatures(
        $issuer_auth_public_key,
        $public_notes,
        $public_notes_signature,
        $content_uri,
        $broader_signature,
        @caller
    );
    if !$result {
        error('signature is wrong');
    }

    INSERT INTO preliminary_credentials (
        id,
        user_id,
        copy_id,
        copy_content_uri,
        copy_content_size,
        copy_encryptor_public_key,
        content_hash,
        issuer_auth_public_key,
        grantee_wallet_identifier,
        locked_until,
        original_id_for_copy,
        inserter_type,
        inserter_id,
        created_at
    )
    VALUES (
        $request_id,
        $caller_user_id,
        $copy_id,
        $content_uri,
        $content_size,
        $encryptor_public_key,
        $content_hash,
        $issuer_auth_public_key,
        $grantee_wallet_identifier,
        $locked_until,
        $original_id,
        'user',
        @caller,
        @block_timestamp
    );
};

-- Delegated write credential actions

-- @generator.description "Add original credential and copy credential with AG on behalf of a user (using delegated write grant given by the user)"
CREATE OR REPLACE ACTION create_preliminary_credentials_by_dwg(
    $request_id UUID,
    $issuer_auth_public_key TEXT,
    $original_encryptor_public_key TEXT,
    $original_id UUID,
    $original_content_uri TEXT,
    $original_content_size INT8,
    $original_public_notes TEXT,
    $original_public_notes_signature TEXT,
    $original_broader_signature TEXT,
    $copy_encryptor_public_key TEXT,
    $copy_id UUID,
    $copy_content_uri TEXT,
    $copy_content_size INT8,
    $copy_public_notes_signature TEXT,
    $copy_broader_signature TEXT,
    $content_hash TEXT, -- For access grant
    $dwg_owner TEXT,
    $dwg_grantee TEXT,
    $dwg_issuer_public_key TEXT,
    $dwg_id UUID,
    $dwg_access_grant_timelock TEXT,
    $dwg_not_before TEXT,
    $dwg_not_after TEXT,
    $dwg_signature TEXT) PUBLIC {

    if $original_id = $copy_id {
        error('the original id and copy id cannot be the same');
    }

    -- We will use the same ids for preliminary credentials as for credentials, so we need to check if they already exist
    if credential_id_in_use($original_id) {
        error('original credential id already in use or reserved in a pending preliminary');
    }
    if credential_id_in_use($copy_id) {
        error('copy credential id already in use or reserved in a pending preliminary');
    }

    if $original_content_size is null OR $copy_content_size is null
            OR $original_content_size <= 0 OR $copy_content_size <= 0 {
        error('content size must be positive');
    }

    $original_uri_valid = idos.validate_content_uri($original_content_uri);
    if !$original_uri_valid {
        error('invalid original content uri');
    }
    $copy_uri_valid = idos.validate_content_uri($copy_content_uri);
    if !$copy_uri_valid {
        error('invalid copy content uri');
    }

    -- MM users are managed by their MM operator only.
    $dwg_owner_user_id := wallet_user_id(normalize_wallet_identifier($dwg_owner));
    if is_mm_user($dwg_owner_user_id) {
        error('delegated write grants are not supported for MM users');
    }
    assert_content_uri_for_user($dwg_owner_user_id, $original_content_uri);
    assert_content_uri_for_user($dwg_owner_user_id, $copy_content_uri);

    if $original_content_uri = $copy_content_uri {
        error('original content uri and copy content uri must differ');
    }

    if content_uri_in_use($original_content_uri) {
        error('original content uri already in use');
    }
    if content_uri_in_use($copy_content_uri) {
        error('copy content uri already in use');
    }

    -- We capture gas upfront to prevent the real credential from being created if the gas is not enough
    -- The gas can be refunded fully or partially
    capture_gas(gas_capture_amount());

    -- Temporary: an issuer is not an inserter/caller. A user grants a DWG to an issuer_key;
    -- the issuer must issue the credential and sign the proof with that same issuer_key.
    -- Today we approximate "same issuer" via delegates sharing an inserter_id.
    -- TODO: once the SDK distinguishes issuer_key from delegate_key, replace with:
    --   if $issuer_auth_public_key != $dwg_issuer_public_key {
    --       error('credentials issuer must be an issuer of delegated write grant');
    --   }
    $the_same_issuer := false;
    for $row in SELECT 1 FROM delegates d1 INNER JOIN delegates d2 ON d1.inserter_id = d2.inserter_id
        WHERE d1.address = lower($issuer_auth_public_key) AND d2.address = lower($dwg_issuer_public_key) LIMIT 1 {
        $the_same_issuer := true;
        break;
    }
    if !$the_same_issuer {
        error('credentials issuer must be an issuer of delegated write grant');
    }

    -- Get the wallet type and public key for XRPL/NEAR wallets from database
    $lookup_owner := normalize_wallet_identifier($dwg_owner);
    $dwg_owner_found bool := false;
    $dwg_owner_wallet_type string := '';
    $dwg_owner_public_key string := '';
    for $wallet in SELECT wallet_type, public_key FROM wallets
        WHERE (wallet_type IN ('EVM', 'XRPL', 'Stellar') AND address = $lookup_owner)
            OR (wallet_type IN ('NEAR', 'FaceSign', 'MM') AND public_key = $lookup_owner) {
        $dwg_owner_found := true;
        $dwg_owner_wallet_type := $wallet.wallet_type;
        $dwg_owner_public_key := $wallet.public_key;
        break;
    }

    if !$dwg_owner_found {
        error('dwg_owner not found');
    }

    -- Will fail if not in the RFC3339 format
    $ag_timelock = idos.parse_date($dwg_access_grant_timelock);

    -- Check the format and precedence
    if !idos.validate_not_usable_times($dwg_not_before, $dwg_not_after) {
        error('dwg_not_before must be before dwg_not_after');
    }

    -- Check if current block timestamp in time range allowed by write grant.
    -- @block_timestamp is a timestamp of previous block, which is can be a few seconds earlier
    -- (max is 6 seconds in current network consensus settings) then a time on a requester's machine.
    -- Also, if requester's machine has wrong time, it can be an issue.
    if parse_unix_timestamp($dwg_not_before, 'YYYY-MM-DD"T"HH24:MI:SS"Z"')::int > (@block_timestamp + 65)
            OR @block_timestamp > parse_unix_timestamp($dwg_not_after, 'YYYY-MM-DD"T"HH24:MI:SS"Z"')::int {

        error('this write grant can only be used after dwg_not_before and before dwg_not_after');
    }

    $dwg_result = idos.dwg_verify_owner(
        $dwg_owner,
        $dwg_owner_wallet_type,
        $dwg_owner_public_key,
        $dwg_grantee,
        $dwg_issuer_public_key,
        $dwg_id::TEXT,
        $dwg_access_grant_timelock,
        $dwg_not_before,
        $dwg_not_after,
        $dwg_signature
    );
    if !$dwg_result {
        error('verify owner failed');
    }

    $original_result = idos.assert_credential_signatures(
        $issuer_auth_public_key,
        $original_public_notes,
        $original_public_notes_signature,
        $original_content_uri,
        $original_broader_signature,
        $lookup_owner
    );
    if !$original_result {
        error('an original credential signature is wrong');
    }

    $copy_result = idos.assert_credential_signatures(
        $issuer_auth_public_key,
        '',
        $copy_public_notes_signature,
        $copy_content_uri,
        $copy_broader_signature,
        $lookup_owner
    );
    if !$copy_result {
        error('a copy credential signature is wrong');
    }

    $verifiable_credential_id = idos.get_verifiable_credential_id($original_public_notes);
    $user_id = wallet_user_id($lookup_owner);

    INSERT INTO preliminary_credentials (
        id,
        user_id,
        original_id,
        original_content_uri,
        original_content_size,
        original_encryptor_public_key,
        copy_id,
        copy_content_uri,
        copy_content_size,
        copy_encryptor_public_key,
        verifiable_credential_id,
        content_hash,
        public_notes,
        issuer_auth_public_key,
        grantee_wallet_identifier,
        locked_until,
        original_id_for_copy,
        inserter_type,
        inserter_id,
        created_at
    )
    VALUES (
        $request_id,
        $user_id,
        $original_id,
        $original_content_uri,
        $original_content_size,
        $original_encryptor_public_key,
        $copy_id,
        $copy_content_uri,
        $copy_content_size,
        $copy_encryptor_public_key,
        CASE WHEN $verifiable_credential_id = '' THEN NULL ELSE $verifiable_credential_id END,
        $content_hash,
        $original_public_notes,
        $issuer_auth_public_key,
        $dwg_grantee,
        $ag_timelock,
        $original_id,
        'dwg',
        $dwg_id::TEXT,
        @block_timestamp
    );

    INSERT INTO consumed_write_grants (
        id,
        owner_wallet_identifier,
        grantee_wallet_identifier,
        issuer_public_key,
        original_credential_id,
        copy_credential_id,
        access_grant_timelock,
        not_usable_before,
        not_usable_after
    ) VALUES (
        $dwg_id,
        $dwg_owner,
        $dwg_grantee,
        $dwg_issuer_public_key,
        $original_id,
        $copy_id,
        $dwg_access_grant_timelock,
        $dwg_not_before,
        $dwg_not_after
    );
};

-- @generator.ignore
CREATE OR REPLACE ACTION get_preliminary_credential_as_gateway($id UUID) PUBLIC VIEW RETURNS (
    id UUID,
    original_id UUID,
    original_content_uri TEXT,
    original_content_size INT8,
    original_encryptor_public_key TEXT,
    copy_id UUID,
    copy_content_uri TEXT,
    copy_content_size INT8,
    copy_encryptor_public_key TEXT,
    inserter_id TEXT,
    created_at INT
) {
    gateway_or_error();

    return SELECT id, original_id, original_content_uri, original_content_size, original_encryptor_public_key,
        copy_id, copy_content_uri, copy_content_size, copy_encryptor_public_key, inserter_id, created_at
        FROM preliminary_credentials WHERE id = $id;
};

-- @generator.ignore
-- The gateway validates and pins the blobs of one specific preliminary row, so finalization
-- must bind to that exact row. Matching only on (original_id, copy_id) is not enough: those
-- columns are not unique, and once a row is removed (stale sweep) its credential ids and
-- content URIs are released, letting a different row be substituted before finalization runs.
-- The ids and URIs alone are not enough either: after the sweep another caller can re-stage
-- the same request id, credential ids and URIs. inserter_id and created_at pin the row to the
-- caller and the transaction that staged it, so a re-staged row never matches.
CREATE OR REPLACE ACTION finalize_credentials_as_gateway(
    $preliminary_id UUID,
    $preliminary_original_id UUID,
    $preliminary_copy_id UUID,
    $preliminary_original_content_uri TEXT,
    $preliminary_copy_content_uri TEXT,
    $preliminary_inserter_id TEXT,
    $preliminary_created_at INT
) PUBLIC {
    gateway_or_error();

    $preliminary_found := false;
    $user_id UUID;
    $original_content_uri TEXT;
    $original_content_size INT8;
    $original_encryptor_public_key TEXT;
    $copy_content_uri TEXT;
    $copy_content_size INT8;
    $copy_encryptor_public_key TEXT;
    $verifiable_credential_id TEXT;
    $content_hash TEXT;
    $public_notes TEXT;
    $issuer_auth_public_key TEXT;
    $grantee_wallet_identifier TEXT;
    $locked_until INT8;
    $original_id_for_copy UUID;
    $inserter_type TEXT;
    $inserter_id TEXT;

    for $row in SELECT
            user_id,
            original_content_uri,
            original_content_size,
            original_encryptor_public_key,
            copy_content_uri,
            copy_content_size,
            copy_encryptor_public_key,
            verifiable_credential_id,
            content_hash,
            public_notes,
            issuer_auth_public_key,
            grantee_wallet_identifier,
            locked_until,
            original_id_for_copy,
            inserter_type,
            inserter_id
            FROM preliminary_credentials
            WHERE id = $preliminary_id AND (
                original_id = $preliminary_original_id
                OR (original_id IS NULL AND $preliminary_original_id IS NULL)
            ) AND (
                copy_id = $preliminary_copy_id
                OR (copy_id IS NULL AND $preliminary_copy_id IS NULL)
            ) AND (
                original_content_uri = $preliminary_original_content_uri
                OR (original_content_uri IS NULL AND $preliminary_original_content_uri IS NULL)
            ) AND (
                copy_content_uri = $preliminary_copy_content_uri
                OR (copy_content_uri IS NULL AND $preliminary_copy_content_uri IS NULL)
            ) AND inserter_id = $preliminary_inserter_id
            AND created_at = $preliminary_created_at {
        $preliminary_found := true;
        $user_id := $row.user_id;
        $original_content_uri := $row.original_content_uri;
        $original_content_size := $row.original_content_size;
        $original_encryptor_public_key := $row.original_encryptor_public_key;
        $copy_content_uri := $row.copy_content_uri;
        $copy_content_size := $row.copy_content_size;
        $copy_encryptor_public_key := $row.copy_encryptor_public_key;
        $verifiable_credential_id := $row.verifiable_credential_id;
        $content_hash := $row.content_hash;
        $public_notes := $row.public_notes;
        $issuer_auth_public_key := $row.issuer_auth_public_key;
        $grantee_wallet_identifier := $row.grantee_wallet_identifier;
        $locked_until := $row.locked_until;
        $original_id_for_copy := $row.original_id_for_copy;
        $inserter_type := $row.inserter_type;
        $inserter_id := $row.inserter_id;
        break;
    }
    if !$preliminary_found {
        error('the preliminary record does not exist or changed since the upload started');
    }

    if mm_user_frozen($user_id) {
        error('user data wipe is in progress');
    }

    if $preliminary_original_id is not null
        AND $preliminary_copy_id is not null
        AND $original_id_for_copy != $preliminary_original_id {
        error('the original_id_for_copy must be the same as the preliminary_original_id');
    }

    -- Insert original credential
    if $preliminary_original_id is not null {
        if $original_content_size is null OR $original_content_size <= 0 {
            error('original content size must be positive');
        }
        if credential_exist($preliminary_original_id) {
            error('the original credential already exists');
        }
        INSERT INTO credentials (
            id,
            user_id,
            verifiable_credential_id,
            public_notes,
            content_uri,
            content_size,
            encryptor_public_key,
            issuer_auth_public_key,
            inserter_type,
            inserter_id
        )
        VALUES (
            $preliminary_original_id,
            $user_id,
            $verifiable_credential_id,
            $public_notes,
            $original_content_uri,
            $original_content_size,
            $original_encryptor_public_key,
            $issuer_auth_public_key,
            $inserter_type,
            $inserter_id
        );
    }

    -- Insert copy credential
    if $preliminary_copy_id is not null {
        if $copy_content_size is null OR $copy_content_size <= 0 {
            error('copy content size must be positive');
        }
        if credential_exist($preliminary_copy_id) {
            error('the copy credential already exists');
        }
        INSERT INTO credentials (
            id,
            user_id,
            verifiable_credential_id,
            public_notes,
            content_uri,
            content_size,
            encryptor_public_key,
            issuer_auth_public_key,
            inserter_type,
            inserter_id
        )
        VALUES (
            $preliminary_copy_id,
            $user_id,
            NULL,
            '',
            $copy_content_uri,
            $copy_content_size,
            $copy_encryptor_public_key,
            $issuer_auth_public_key,
            $inserter_type,
            $inserter_id
        );

        INSERT INTO shared_credentials (original_id, copy_id)
            VALUES ($original_id_for_copy, $preliminary_copy_id);

        create_access_grant(
            $grantee_wallet_identifier,
            $preliminary_copy_id,
            $locked_until,
            $content_hash,
            $inserter_type,
            $inserter_id
        );
    }

    DELETE FROM preliminary_credentials WHERE id = $preliminary_id;
};

-- @generator.ignore
CREATE OR REPLACE ACTION get_stale_preliminary_as_gateway($age_seconds INT) PUBLIC VIEW RETURNS table (
    id UUID,
    original_id UUID,
    original_content_uri TEXT,
    original_content_size INT8,
    copy_id UUID,
    copy_content_uri TEXT,
    copy_content_size INT8,
    created_at INT
) {
    gateway_or_error();

    if $age_seconds is null or $age_seconds <= 0 {
        error('age_seconds must be positive');
    }

    return SELECT id, original_id, original_content_uri, original_content_size, copy_id,
        copy_content_uri, copy_content_size, created_at
        FROM preliminary_credentials
        WHERE (@block_timestamp - created_at) > $age_seconds;
};

-- @generator.ignore
CREATE OR REPLACE ACTION delete_stale_preliminary_as_gateway($age_seconds INT) PUBLIC {
    gateway_or_error();

    if $age_seconds is null or $age_seconds <= 0 {
        error('age_seconds must be positive');
    }

    -- A swept preliminary never became a credential, so release the delegated write grant it
    -- consumed (inserter_id holds the dwg id): the issuer can retry with the same grant.
    for $row in SELECT inserter_id FROM preliminary_credentials
        WHERE inserter_type = 'dwg' AND (@block_timestamp - created_at) > $age_seconds {
        $dwg_id := $row.inserter_id::UUID;
        DELETE FROM consumed_write_grants WHERE id = $dwg_id;
    }

    DELETE FROM preliminary_credentials WHERE (@block_timestamp - created_at) > $age_seconds;
};

-- @generator.ignore
CREATE OR REPLACE ACTION get_credential_deletion_request_as_gateway($credential_id UUID)
PUBLIC VIEW RETURNS (found BOOL, content_uri TEXT, content_size INT8) {
    gateway_or_error();

    for $row in SELECT content_uri, content_size FROM credential_deletion_requests
        WHERE credential_id = $credential_id {
        return true, $row.content_uri, $row.content_size;
    }

    return false, null, null;
};

-- @generator.ignore
CREATE OR REPLACE ACTION credential_deletion_requests_as_gateway() PUBLIC VIEW RETURNS table (
    credential_id UUID,
    content_uri TEXT,
    content_size INT8,
    created_at INT
) {
    gateway_or_error();

    return SELECT credential_id, content_uri, content_size, created_at FROM credential_deletion_requests;
};

-- @generator.ignore
CREATE OR REPLACE ACTION authorize_credential_deletion_as_gateway(
    $credential_id UUID,
    $wallet_identifier TEXT
) PUBLIC VIEW RETURNS (authorized BOOL, content_uri TEXT, content_size INT8, reason TEXT) {
    gateway_or_error();
    $wallet_identifier := normalize_wallet_identifier($wallet_identifier);

    $req_uri TEXT;
    $req_size INT8;
    $found := false;
    for $row in SELECT content_uri, content_size FROM credential_deletion_requests
        WHERE credential_id = $credential_id {
        $req_uri := $row.content_uri;
        $req_size := $row.content_size;
        $found := true;
        break;
    }
    if !$found {
        return false, null, null, 'not_requested';
    }

    -- ukyc:// credentials are only removed by a full MM user data wipe.
    if is_ukyc_content_uri($req_uri) {
        return false, null, null, 'forbidden';
    }

    -- Same access model as authorize_blob_fetch_as_gateway: grantee or owner.
    for $row in SELECT 1 FROM access_grants
        WHERE data_id = $credential_id
            AND ag_grantee_wallet_identifier = $wallet_identifier {
        return true, $req_uri, $req_size, '';
    }

    $user_id = wallet_user_id($wallet_identifier);
    for $row in SELECT 1 FROM credentials WHERE id = $credential_id AND user_id = $user_id {
        return true, $req_uri, $req_size, '';
    }

    return false, null, null, 'forbidden';
};

-- @generator.ignore
CREATE OR REPLACE ACTION finalize_credential_deletion_as_gateway($credential_id UUID) PUBLIC {
    gateway_or_error();

    $found := false;
    for $row in SELECT 1 FROM credential_deletion_requests WHERE credential_id = $credential_id {
        $found := true;
        break;
    }
    if !$found {
        error('credential deletion was not requested');
    }

    DELETE FROM credential_deletion_requests WHERE credential_id = $credential_id;
    DELETE FROM credentials WHERE id = $credential_id;
    DELETE FROM access_grants WHERE data_id = $credential_id;
};

-- @generator.ignore
CREATE OR REPLACE ACTION authorize_blob_fetch_as_gateway(
    $credential_id UUID,
    $wallet_identifier TEXT
) PUBLIC VIEW RETURNS (authorized BOOL, content_uri TEXT, content_size INT8) {
    gateway_or_error();
    $wallet_identifier := normalize_wallet_identifier($wallet_identifier);

    -- ukyc:// blobs are only served to MM operators (authorize_mm_blob_fetch_as_gateway).
    if credential_is_ukyc($credential_id) {
        return false, null, null;
    }

    for $row in SELECT c.content_uri, c.content_size FROM credentials AS c
        INNER JOIN access_grants AS ag ON c.id = ag.data_id
        WHERE c.id = $credential_id
            AND ag.ag_grantee_wallet_identifier = $wallet_identifier {

        return true, $row.content_uri, $row.content_size;
    }

    $user_id = wallet_user_id($wallet_identifier);
    for $row in SELECT content_uri, content_size FROM credentials WHERE id = $credential_id AND user_id = $user_id {

        return true, $row.content_uri, $row.content_size;
    }

    return false, null, null;
};

CREATE OR REPLACE ACTION credential_exist_as_inserter($id UUID) PUBLIC VIEW RETURNS (credential_exist BOOL) {
    get_inserter();
    return credential_exist($id);
};

-- @generator.returnOptional "content", "content_uri", "content_size", "inserter_type", "inserter_id"
CREATE OR REPLACE ACTION get_credential_owned ($id UUID) PUBLIC VIEW RETURNS table (
    id UUID,
    user_id UUID,
    public_notes TEXT,
    content TEXT,
    content_uri TEXT,
    content_size INT8,
    encryptor_public_key TEXT,
    issuer_auth_public_key TEXT,
    inserter_type TEXT,
    inserter_id TEXT
) {
    $caller_user_id := caller_user_id();
    return SELECT DISTINCT c.id, c.user_id, c.public_notes, c.content, c.content_uri, c.content_size, c.encryptor_public_key, c.issuer_auth_public_key, c.inserter_type, c.inserter_id
        FROM credentials AS c
        WHERE c.id = $id
        AND c.user_id = $caller_user_id;
};

-- As a credential copy doesn't contain PUBLIC notes, we return respective original credential PUBLIC notes
-- @generator.returnOptional "content", "content_uri", "content_size", "inserter_type", "inserter_id"
CREATE OR REPLACE ACTION get_credential_shared ($id UUID) PUBLIC VIEW RETURNS table (
    id UUID,
    user_id UUID,
    public_notes TEXT,
    content TEXT,
    content_uri TEXT,
    content_size INT8,
    encryptor_public_key TEXT,
    issuer_auth_public_key TEXT,
    inserter_type TEXT,
    inserter_id TEXT
) {
    if !credential_exist($id) {
        error('the credential does not exist');
    }

    $ag_granted bool := false;

    for $int_ag_row in SELECT 1 FROM access_grants WHERE data_id = $id AND ag_grantee_wallet_identifier = @caller {
        $ag_granted := true;
        break;
    }

    if !$ag_granted {
        error('the credential is not shared with the caller');
    }

    return SELECT c.id, c.user_id, oc.public_notes, c.content, c.content_uri, c.content_size, c.encryptor_public_key, c.issuer_auth_public_key, c.inserter_type, c.inserter_id
        FROM credentials AS c
        LEFT JOIN shared_credentials ON c.id = shared_credentials.copy_id
        LEFT JOIN credentials as oc ON shared_credentials.original_id = oc.id
        WHERE c.id = $id;
};

CREATE OR REPLACE ACTION get_sibling_credential_id ($content_hash TEXT) PUBLIC VIEW RETURNS (id UUID) {
    for $row in SELECT c.id FROM credentials as c INNER JOIN access_grants as ag ON c.id = ag.data_id
        WHERE ag.content_hash = $content_hash AND ag.ag_grantee_wallet_identifier = @caller {
            return $row.id;
        }
};

CREATE OR REPLACE ACTION credential_belongs_to_caller($id UUID) PRIVATE VIEW RETURNS (belongs BOOL) {
    $caller_user_id := caller_user_id();
    for $row in SELECT 1 from credentials
        WHERE id = $id
        AND user_id=$caller_user_id {
        return true;
    }

    return false;
};

CREATE OR REPLACE ACTION credential_exist($id UUID) PRIVATE VIEW RETURNS (credential_exist BOOL) {
    for $row in SELECT 1 FROM credentials WHERE id = $id {
        return true;
    }
    return false;
};

CREATE OR REPLACE ACTION credential_id_in_use($id UUID) PRIVATE VIEW RETURNS (in_use BOOL) {
    if credential_exist($id) {
        return true;
    }
    for $row in SELECT 1 FROM preliminary_credentials
        WHERE original_id = $id OR copy_id = $id {
        return true;
    }
    return false;
};

CREATE OR REPLACE ACTION content_uri_in_use($uri TEXT) PRIVATE VIEW RETURNS (in_use BOOL) {
    if $uri is null {
        return false;
    }
    for $row in SELECT 1 FROM credentials WHERE content_uri = $uri {
        return true;
    }
    for $row in SELECT 1 FROM preliminary_credentials
        WHERE original_content_uri = $uri OR copy_content_uri = $uri {
        return true;
    }
    return false;
};

CREATE OR REPLACE ACTION credential_deletion_requested($id UUID) PRIVATE VIEW RETURNS (requested BOOL) {
    for $row in SELECT 1 FROM credential_deletion_requests WHERE credential_id = $id {
        return true;
    }
    return false;
};

-- MM users' credentials must use UKYC Storage (ukyc://); everyone else's use IPFS.
CREATE OR REPLACE ACTION assert_content_uri_for_user($user_id UUID, $uri TEXT) PRIVATE VIEW {
    $scheme = idos.content_uri_scheme($uri);
    if is_mm_user($user_id) {
        if $scheme != 'ukyc' {
            error('MM user credentials require ukyc:// content uri');
        }
    } else {
        if $scheme != 'ipfs' {
            error('credentials require ipfs:// content uri');
        }
    }
};

CREATE OR REPLACE ACTION credential_is_ukyc($id UUID) PRIVATE VIEW RETURNS (is_ukyc BOOL) {
    for $row in SELECT content_uri FROM credentials WHERE id = $id {
        return is_ukyc_content_uri($row.content_uri);
    }
    return false;
};


-- MM OPERATOR ACTIONS
-- An MM operator (see mm_operators) creates MM users, stages their ukyc:// credentials and
-- freezes them for a data wipe. It only acts on the MM users it created, and every action
-- also needs a valid UKYC storage token ($storage_token, the bare base64url envelope) minted
-- by the user's app: the operator key alone can't do anything to an MM user. Tokens are
-- verified at @block_timestamp (the last block's time in view calls).

-- @generator.description "Get an MM user managed by the calling MM operator by a storage token of the user (any operation)"
CREATE OR REPLACE ACTION get_user_as_mm_operator($storage_token TEXT) PUBLIC VIEW RETURNS table (
    id UUID,
    recipient_encryption_public_key TEXT,
    frozen BOOL
) {
    $operator_name := get_inserter_name(get_mm_operator());
    $mm_public_key, _ := idos.verify_storage_token($storage_token, 'any');
    return SELECT u.id, u.recipient_encryption_public_key, wipe_request.user_id IS NOT NULL AS frozen
        FROM users AS u
        INNER JOIN wallets AS w ON w.user_id = u.id
        LEFT JOIN mm_user_wipe_requests AS wipe_request ON wipe_request.user_id = u.id
        WHERE w.wallet_type = 'MM'
            AND w.public_key = $mm_public_key
            AND u.inserter = $operator_name;
};

-- The MM wallet key is the storage token's signing key (write token).
-- @generator.description "Create an MM user with its MM wallet as an MM operator"
CREATE OR REPLACE ACTION create_user_as_mm_operator(
    $id UUID,
    $recipient_encryption_public_key TEXT,
    $wallet_id UUID,
    $storage_token TEXT
) PUBLIC {
    capture_gas(gas_capture_amount());

    $operator_name := get_inserter_name(get_mm_operator());
    $mm_public_key, _ := idos.verify_storage_token($storage_token, 'write');

    for $row in SELECT 1 FROM wallets
        WHERE (wallet_type IN ('NEAR', 'Stellar', 'XRPL', 'FaceSign', 'MM') AND public_key = $mm_public_key)
            OR (wallet_type = 'MM' AND address = $mm_public_key) {
        error('wallet public key already exists in idos');
    }

    INSERT INTO users (id, recipient_encryption_public_key, encryption_password_store, inserter)
        VALUES ($id, $recipient_encryption_public_key, 'mm', $operator_name);

    INSERT INTO wallets (id, user_id, address, public_key, wallet_type, inserter)
        VALUES ($wallet_id, $id, $mm_public_key, $mm_public_key, 'MM', $operator_name);
};

-- Needs a read token of the user for the user's storage.
-- @generator.description "Get the credentials of an MM user as its MM operator (none while a data wipe is in progress)"
CREATE OR REPLACE ACTION get_credentials_as_mm_operator($user_id UUID, $storage_token TEXT) PUBLIC VIEW RETURNS table (
    id UUID,
    user_id UUID,
    public_notes TEXT,
    content_uri TEXT,
    content_size INT8,
    encryptor_public_key TEXT,
    issuer_auth_public_key TEXT,
    inserter_type TEXT,
    inserter_id TEXT
) {
    $operator := get_mm_operator();
    $mm_public_key, $storage_id := idos.verify_storage_token($storage_token, 'read');
    assert_storage_token_user($user_id, $mm_public_key);
    assert_mm_operator_manages($operator, $user_id);
    assert_storage_token_storage($user_id, $storage_id);

    return SELECT c.id, c.user_id, c.public_notes, c.content_uri, c.content_size, c.encryptor_public_key,
        c.issuer_auth_public_key, c.inserter_type, c.inserter_id
        FROM credentials AS c
        LEFT JOIN mm_user_wipe_requests AS wipe_request ON wipe_request.user_id = c.user_id
        WHERE c.user_id = $user_id AND wipe_request.user_id IS NULL;
};

-- Like create_preliminary_credential, for an MM user. The issuer signs with the user's MM
-- wallet public key as the recipient wallet. Needs a write token of the user; the content URI's
-- storage must be the token's storage and the user's storage (the first credential defines it).
-- @generator.description "Create a preliminary ukyc:// credential for an MM user as its MM operator"
CREATE OR REPLACE ACTION create_preliminary_credential_as_mm_operator(
    $request_id UUID,
    $user_id UUID,
    $credential_id UUID,
    $issuer_auth_public_key TEXT,
    $encryptor_public_key TEXT,
    $content_uri TEXT,
    $content_size INT8,
    $content_hash TEXT,
    $public_notes TEXT,
    $public_notes_signature TEXT,
    $broader_signature TEXT,
    $storage_token TEXT
) PUBLIC {
    capture_gas(gas_capture_amount());

    $operator := get_mm_operator();
    $token_public_key, $token_storage_id := idos.verify_storage_token($storage_token, 'write');
    assert_storage_token_user($user_id, $token_public_key);
    assert_mm_operator_manages($operator, $user_id);
    if mm_user_frozen($user_id) {
        error('user data wipe is in progress');
    }

    if credential_id_in_use($credential_id) {
        error('credential id already in use or reserved in a pending preliminary');
    }

    if $content_size is null {
        error('content size must be positive');
    }
    if $content_size <= 0 {
        error('content size must be positive');
    }

    $content_uri_valid = idos.validate_content_uri($content_uri);
    if !$content_uri_valid {
        error('invalid content uri');
    }

    assert_content_uri_for_user($user_id, $content_uri);

    $content_storage_id := idos.ukyc_storage_id($content_uri);
    if $content_storage_id is null {
        error('credential storage does not match the storage token');
    }
    if $content_storage_id != $token_storage_id {
        error('credential storage does not match the storage token');
    }
    if !mm_user_storage_matches($user_id, $content_storage_id) {
        error('credential storage does not match the user storage');
    }

    if content_uri_in_use($content_uri) {
        error('content uri already in use');
    }

    $result = idos.assert_credential_signatures($issuer_auth_public_key, $public_notes, $public_notes_signature, $content_uri, $broader_signature, $token_public_key);
    if !$result {
        error('signature is wrong');
    }

    $verifiable_credential_id = idos.get_verifiable_credential_id($public_notes);

    INSERT INTO preliminary_credentials (
        id,
        user_id,
        original_id,
        original_content_uri,
        original_content_size,
        original_encryptor_public_key,
        verifiable_credential_id,
        content_hash,
        public_notes,
        issuer_auth_public_key,
        inserter_type,
        inserter_id,
        created_at
    )
    VALUES (
        $request_id,
        $user_id,
        $credential_id,
        $content_uri,
        $content_size,
        $encryptor_public_key,
        CASE WHEN $verifiable_credential_id = '' THEN NULL ELSE $verifiable_credential_id END,
        $content_hash,
        $public_notes,
        $issuer_auth_public_key,
        'mm_operator',
        $operator::TEXT,
        @block_timestamp
    );
};

-- Freezes the MM user: no new credentials, no reads, no finalize. The gateway deletes the
-- user once the UKYC storage is deleted (finalize_mm_user_wipe_as_gateway). No cancel.
-- Needs a delete token of the user for the user's storage, also when already requested.
-- @generator.description "Request a data wipe of an MM user as its MM operator"
CREATE OR REPLACE ACTION request_user_wipe_as_mm_operator($user_id UUID, $storage_token TEXT) PUBLIC {
    capture_gas(gas_capture_amount());

    $operator := get_mm_operator();
    $mm_public_key, $storage_id := idos.verify_storage_token($storage_token, 'delete');
    assert_storage_token_user($user_id, $mm_public_key);
    assert_mm_operator_manages($operator, $user_id);
    assert_storage_token_storage($user_id, $storage_id);

    if mm_user_frozen($user_id) {
        return;
    }

    INSERT INTO mm_user_wipe_requests (user_id, requested_by, created_at)
        VALUES ($user_id, $operator::TEXT, @block_timestamp);
};


-- MM GATEWAY ACTIONS
-- $operator_wallet is the MM operator's KGW session key. $storage_token is the user's raw
-- storage token: blob-gateway checks it, and kwild checks it again here (signature, audience,
-- expiry, operation) and takes the user's key and storage from it. These are view actions, so
-- the token never reaches the chain. A token that fails the check fails the call.
-- storage_mismatch: the token is for another storage than the row's ukyc:// content URIs
-- (upload, blob fetch) or the user's storage (wipe); blob-gateway must not touch UKYC then.

-- @generator.ignore
CREATE OR REPLACE ACTION authorize_mm_upload_as_gateway(
    $operator_wallet TEXT,
    $request_id UUID,
    $storage_token TEXT
) PUBLIC VIEW RETURNS (authorized BOOL, reason TEXT) {
    gateway_or_error();

    $mm_public_key, $storage_id := idos.verify_storage_token($storage_token, 'write');

    $operator := get_mm_operator_for($operator_wallet);
    if $operator is null {
        return false, 'not_mm_operator';
    }

    $found := false;
    $user_id UUID;
    $original_content_uri TEXT;
    $copy_content_uri TEXT;
    for $row in SELECT user_id, original_content_uri, copy_content_uri FROM preliminary_credentials WHERE id = $request_id {
        $found := true;
        $user_id := $row.user_id;
        $original_content_uri := $row.original_content_uri;
        $copy_content_uri := $row.copy_content_uri;
        break;
    }
    if !$found {
        return false, 'not_found';
    }

    if !mm_operator_manages($operator, $user_id) {
        return false, 'forbidden';
    }
    if !mm_public_key_matches($user_id, $mm_public_key) {
        return false, 'forbidden';
    }

    -- Every content URI of the row must be in the token's storage, and there must be one.
    $has_uri := false;
    if $original_content_uri is not null {
        if !ukyc_uri_in_storage($original_content_uri, $storage_id) {
            return false, 'storage_mismatch';
        }
        $has_uri := true;
    }
    if $copy_content_uri is not null {
        if !ukyc_uri_in_storage($copy_content_uri, $storage_id) {
            return false, 'storage_mismatch';
        }
        $has_uri := true;
    }
    if !$has_uri {
        return false, 'storage_mismatch';
    }

    if mm_user_frozen($user_id) {
        return false, 'frozen';
    }

    return true, '';
};

-- @generator.ignore
CREATE OR REPLACE ACTION authorize_mm_blob_fetch_as_gateway(
    $operator_wallet TEXT,
    $credential_id UUID,
    $storage_token TEXT
) PUBLIC VIEW RETURNS (authorized BOOL, content_uri TEXT, content_size INT8, reason TEXT) {
    gateway_or_error();

    $mm_public_key, $storage_id := idos.verify_storage_token($storage_token, 'read');

    $operator := get_mm_operator_for($operator_wallet);
    if $operator is null {
        return false, null, null, 'not_mm_operator';
    }

    $found := false;
    $user_id UUID;
    $content_uri TEXT;
    $content_size INT8;
    for $row in SELECT user_id, content_uri, content_size FROM credentials WHERE id = $credential_id {
        $found := true;
        $user_id := $row.user_id;
        $content_uri := $row.content_uri;
        $content_size := $row.content_size;
        break;
    }
    if !$found {
        return false, null, null, 'not_found';
    }

    if !mm_operator_manages($operator, $user_id) {
        return false, null, null, 'forbidden';
    }
    if !mm_public_key_matches($user_id, $mm_public_key) {
        return false, null, null, 'forbidden';
    }
    if !ukyc_uri_in_storage($content_uri, $storage_id) {
        return false, null, null, 'storage_mismatch';
    }

    if mm_user_frozen($user_id) {
        return false, null, null, 'frozen';
    }

    return true, $content_uri, $content_size, '';
};

-- storage_mismatch: the user has a storage (mm_user_storage_id) and the delete token is for
-- another one; blob-gateway must not delete anything then.
-- @generator.ignore
CREATE OR REPLACE ACTION authorize_mm_user_wipe_as_gateway(
    $operator_wallet TEXT,
    $storage_token TEXT
) PUBLIC VIEW RETURNS (authorized BOOL, reason TEXT) {
    gateway_or_error();

    $mm_public_key, $storage_id := idos.verify_storage_token($storage_token, 'delete');

    $operator := get_mm_operator_for($operator_wallet);
    if $operator is null {
        return false, 'not_mm_operator';
    }

    $user_id := mm_user_id($mm_public_key);
    if $user_id is null {
        return false, 'no_user';
    }

    if !mm_operator_manages($operator, $user_id) {
        return false, 'forbidden';
    }

    if !mm_user_storage_matches($user_id, $storage_id) {
        return false, 'storage_mismatch';
    }

    if !mm_user_frozen($user_id) {
        return false, 'not_requested';
    }

    return true, '';
};

-- Call only after the UKYC storage was deleted. Deleting the user cascades to its wallets,
-- credentials, preliminary credentials, attributes, owned access grants and the wipe request.
-- @generator.ignore
CREATE OR REPLACE ACTION finalize_mm_user_wipe_as_gateway($mm_public_key TEXT) PUBLIC {
    gateway_or_error();

    $user_id := mm_user_id($mm_public_key);
    if $user_id is null {
        return;
    }

    if !mm_user_frozen($user_id) {
        error('user data wipe was not requested');
    }

    DELETE FROM users WHERE id = $user_id;
};


-- ATTRIBUTE ACTIONS

-- @generator.description "Add a new attribute as inserter"
CREATE OR REPLACE ACTION add_attribute_as_inserter($id UUID, $user_id UUID, $attribute_key TEXT, $value TEXT) PUBLIC {
    capture_gas(gas_capture_amount());

    $inserter := get_inserter();
    assert_not_mm_user($user_id);
    INSERT INTO user_attributes (id, user_id, attribute_key, value, inserter)
    VALUES ($id, $user_id, $attribute_key, $value, $inserter);
};

-- @generator.description  "Create a new attribute in your idOS profile"
CREATE OR REPLACE ACTION add_attribute($id UUID, $attribute_key TEXT, $value TEXT) PUBLIC {
    capture_gas(gas_capture_amount());

    $caller_user_id := caller_user_id();
    INSERT INTO user_attributes (id, user_id, attribute_key, value)
    VALUES (
        $id,
        $caller_user_id,
        $attribute_key,
        $value
    );
};

CREATE OR REPLACE ACTION get_attributes() PUBLIC VIEW returns table (
    id UUID,
    user_id UUID,
    attribute_key TEXT,
    value TEXT,
    original_id UUID
) {
    $caller_user_id := caller_user_id();
    return SELECT DISTINCT ha.id, ha.user_id, ha.attribute_key, ha.value, sha.original_id AS original_id
        FROM user_attributes AS ha
        LEFT JOIN shared_user_attributes AS sha ON ha.id = sha.copy_id
        WHERE ha.user_id = $caller_user_id;
};

-- @generator.description "Edit an existing attribute"
CREATE OR REPLACE ACTION edit_attribute($id UUID, $attribute_key TEXT, $value TEXT) PUBLIC {
    capture_gas(gas_capture_amount());

    $caller_user_id := caller_user_id();
    for $row in SELECT 1 FROM user_attributes AS ha
                INNER JOIN shared_user_attributes AS sha on ha.id = sha.copy_id
                WHERE ha.id = $id
                AND ha.user_id=$caller_user_id {
        error('Can not edit shared attribute');
    }

    UPDATE user_attributes
    SET attribute_key=$attribute_key, value=$value
    WHERE id=$id
    AND user_id=$caller_user_id;
};

-- @generator.description "Remove an existing attribute"
CREATE OR REPLACE ACTION remove_attribute($id UUID) PUBLIC {
    capture_gas(gas_capture_amount());

    $caller_user_id := caller_user_id();
    DELETE FROM user_attributes
    WHERE id=$id
    AND user_id=$caller_user_id;
};

-- @generator.description "Share an attribute"
CREATE OR REPLACE ACTION share_attribute($id UUID, $original_attribute_id UUID, $attribute_key TEXT, $value TEXT) PUBLIC {
    capture_gas(gas_capture_amount());

    $caller_user_id := caller_user_id();
    INSERT INTO user_attributes (id, user_id, attribute_key, value)
    VALUES (
        $id,
        $caller_user_id,
        $attribute_key,
        $value
    );

    INSERT INTO shared_user_attributes (original_id, copy_id)
    VALUES ($original_attribute_id, $id);
};


-- WRITE GRANTS ACTIONS

CREATE OR REPLACE ACTION dwg_message(
    $owner_wallet_identifier TEXT,
    $grantee_wallet_identifier TEXT,
    $issuer_public_key TEXT,
    $id UUID,
    $access_grant_timelock TEXT, -- Must be in yyyy-mm-ddThh:mm:ssZ format
    $not_usable_before TEXT, -- Must be in yyyy-mm-ddThh:mm:ssZ format
    $not_usable_after TEXT -- Must be in yyyy-mm-ddThh:mm:ssZ format
) PUBLIC VIEW returns (message TEXT) {
    -- Will fail if not in the yyyy-mm-ddThh:mm:ssZ format, and not comply to RFC3339
    idos.parse_date($access_grant_timelock);

    -- Check the format and precedence
    if !idos.validate_not_usable_times($not_usable_before, $not_usable_after) {
        error('not_usable_before must be before not_usable_after');
    }

    return idos.dwg_message(
        $owner_wallet_identifier,
        $grantee_wallet_identifier,
        $issuer_public_key,
        $id::TEXT,
        $access_grant_timelock,
        $not_usable_before,
        $not_usable_after
    );
};


-- ACCESS GRANTS ACTIONS

-- @generator.description "Revoke an Access Grant from idOS"
CREATE OR REPLACE ACTION revoke_access_grant ($id UUID) PUBLIC {
    capture_gas(gas_capture_amount());

    $caller_user_id := caller_user_id();
    $ag_exist := false;
    for $row in SELECT 1 FROM access_grants WHERE id = $id
        AND ag_owner_user_id = $caller_user_id {
        $ag_exist := true;
    }

    if !$ag_exist {
        error('the access grant not found');
    }

    for $row2 in SELECT 1 FROM access_grants WHERE id = $id
        AND locked_until >= @block_timestamp
        AND ag_owner_user_id = $caller_user_id {
        error('the grant is locked');
    }

    DELETE FROM access_grants
    WHERE id = $id
    AND ag_owner_user_id = $caller_user_id;
};

-- @generator.returnOptional "content_hash"
CREATE OR REPLACE ACTION get_access_grants_owned () PUBLIC VIEW RETURNS table (
    id UUID,
    ag_owner_user_id UUID,
    ag_grantee_wallet_identifier TEXT,
    data_id UUID,
    locked_until INT,
    content_hash TEXT,
    inserter_type TEXT,
    inserter_id TEXT
) {
    $caller_user_id := caller_user_id();
    return SELECT id, ag_owner_user_id, ag_grantee_wallet_identifier, data_id, locked_until, content_hash, inserter_type, inserter_id FROM access_grants
        WHERE ag_owner_user_id = $caller_user_id;
};

-- As arguments can be undefined (user can not send them at all), we have to have default values: page=1, size=20
-- Page number starts from 1, as UI usually shows to user in pagination element
-- Ordering is consistent because we use height as first ordering parameter
-- @generator.paramOptional "user_id"
-- @generator.returnOptional "content_hash"
CREATE OR REPLACE ACTION get_access_grants_granted ($user_id UUID, $page INT, $size INT) PUBLIC VIEW RETURNS table (
    id UUID,
    ag_owner_user_id UUID,
    ag_grantee_wallet_identifier TEXT,
    data_id UUID,
    locked_until INT,
    content_hash TEXT,
    inserter_type TEXT,
    inserter_id TEXT
) {
    $index int := 0;
    if $page < 1 {
        error('page has to be a positive integer');
    } else {
        $index := $page - 1;
    }

    $limit int := 20;
    if $size < 1 {
        error('size has to be a positive integer');
    } else {
        $limit := $size;
    }

    $offset int := $index * $limit;

    if $user_id is null {
      return SELECT id, ag_owner_user_id, ag_grantee_wallet_identifier, data_id, locked_until, content_hash, inserter_type, inserter_id
        FROM access_grants
        WHERE ag_grantee_wallet_identifier = @caller
        ORDER BY height ASC, id ASC LIMIT $limit OFFSET $offset;
    } else {
      return SELECT id, ag_owner_user_id, ag_grantee_wallet_identifier, data_id, locked_until, content_hash, inserter_type, inserter_id
        FROM access_grants
        WHERE ag_grantee_wallet_identifier = @caller
            AND ag_owner_user_id = $user_id
        ORDER BY height ASC, id ASC LIMIT $limit OFFSET $offset;
    }
};

-- @generator.paramOptional "user_id"
CREATE OR REPLACE ACTION get_access_grants_granted_count ($user_id UUID) PUBLIC VIEW RETURNS (count INT) {
    if $user_id is null {
      for $row in SELECT COUNT(1) as count FROM access_grants WHERE ag_grantee_wallet_identifier =  @caller {
        return $row.count;
      }
    } else {
      for $row in SELECT COUNT(1) as count FROM access_grants
        WHERE ag_grantee_wallet_identifier =  @caller
            AND ag_owner_user_id = $user_id {
        return $row.count;
      }
    }
};

CREATE OR REPLACE ACTION has_locked_access_grants($id UUID) PUBLIC VIEW RETURNS (has BOOL) {
    $caller_user_id := caller_user_id();
    for $ag_row in SELECT 1 FROM access_grants
            WHERE data_id = $id
            AND ag_owner_user_id = $caller_user_id
            AND locked_until >= @block_timestamp LIMIT 1 {
        return true;
    }

    return false;
};

-- @generator.description "Create a new access grant"
CREATE OR REPLACE ACTION create_access_grant(
    $grantee_wallet_identifier TEXT,
    $data_id UUID,
    $locked_until INT,
    $content_hash TEXT,
    $inserter_type TEXT,
    $inserter_id TEXT
) PRIVATE {
    $grantee_wallet_identifier := normalize_wallet_identifier($grantee_wallet_identifier);

    if credential_deletion_requested($data_id) {
        error('credential deletion already requested');
    }

    if credential_is_ukyc($data_id) {
        error('ukyc credentials cannot be shared');
    }

    $user_id TEXT := '';
    for $row in SELECT user_id from credentials WHERE id = $data_id {
        $user_id := $row.user_id::TEXT;
        break;
    }
    -- data_id is an id of a copy. It always has a user. So if no user found then there is no credential found.
    if $user_id == '' {
        error('the credential, that the AG is for, does not exist');
    }

    for $row3 in SELECT 1 FROM access_grants WHERE id = uuid_generate_v5('31276fd4-105f-4ff7-9f64-644942c14b79'::UUID, format('%s-%s-%s', $grantee_wallet_identifier, $data_id, $locked_until::TEXT)) {
        error('a grant with the same grantee, copy_credential_id, and locked_until already exists');
    }


    INSERT INTO access_grants (
        id,
        ag_owner_user_id,
        ag_grantee_wallet_identifier,
        data_id,
        locked_until,
        content_hash,
        height,
        inserter_type,
        inserter_id
    ) VALUES (
        uuid_generate_v5('31276fd4-105f-4ff7-9f64-644942c14b79'::UUID, format('%s-%s-%s', $grantee_wallet_identifier, $data_id, $locked_until::TEXT)),
        $user_id::UUID,
        $grantee_wallet_identifier,
        $data_id,
        $locked_until,
        $content_hash,
        @height,
        $inserter_type,
        $inserter_id
    );
};

-- @generator.returnOptional "content_hash"
CREATE OR REPLACE ACTION get_access_grants_for_credential($credential_id UUID) PUBLIC VIEW RETURNS table (
    id UUID,
    ag_owner_user_id UUID,
    ag_grantee_wallet_identifier TEXT,
    data_id UUID,
    locked_until INT,
    content_hash TEXT,
    inserter_type TEXT,
    inserter_id TEXT
) {
    return SELECT id, ag_owner_user_id, ag_grantee_wallet_identifier, data_id, locked_until, content_hash, inserter_type, inserter_id
        FROM access_grants WHERE data_id = $credential_id AND ag_grantee_wallet_identifier = @caller;
};

-- OTHER ACTIONS

-- Should we improve it to work with near wallets too?
-- @generator.notAuthorized
CREATE OR REPLACE ACTION has_profile($address TEXT) PUBLIC VIEW returns (has_profile BOOL) {
    return wallet_user_id(normalize_wallet_identifier($address)) is not null;
};
-- GAS AND FEES

CREATE OR REPLACE ACTION is_evm_address($address TEXT) PRIVATE VIEW RETURNS (is_evm_address BOOL) {
    IF $address IS NULL { RETURN false; }
    IF length($address) != 42 { RETURN false; }
    IF substring($address, 1, 2) != '0x' { RETURN false; }

    $body := lower(substring($address, 3, 40));
    IF ltrim($body, '0123456789abcdef') != '' { RETURN false; }

    RETURN encode(decode($body, 'hex'), 'hex') = $body;
};

-- @generator.description "Set the caller as a payer for a specific EVM address"
CREATE OR REPLACE ACTION set_caller_payer($address TEXT) PUBLIC {
    IF NOT is_evm_address(@caller) { ERROR('Caller has to be an EVM address'); }
    capture_gas(gas_capture_amount());

    INSERT INTO caller_payers(address, payer) VALUES ($address, @caller) ON CONFLICT DO NOTHING;
};

CREATE OR REPLACE ACTION check_caller_payer($address TEXT) PUBLIC VIEW RETURNS (is_payer BOOL) {
    IF NOT is_evm_address(@caller) { ERROR('Caller has to be an EVM address'); }

    FOR $row in SELECT 1 FROM caller_payers WHERE address = $address AND payer = @caller {
        RETURN true;
    }
    RETURN false;
};

-- @generator.description "Remove the caller as a payer for a specific EVM address"
CREATE OR REPLACE ACTION unset_caller_payer($address TEXT) PUBLIC {
    IF NOT is_evm_address(@caller) { ERROR('Caller has to be an EVM address'); }
    capture_gas(gas_capture_amount());

    DELETE FROM caller_payers WHERE address = $address AND payer = @caller;
};

CREATE OR REPLACE ACTION check_balance($address TEXT, $token TEXT) PUBLIC VIEW RETURNS (balance NUMERIC(78,0)) {
    $balance NUMERIC(78,0);

    if $token == 'IDOS' {
        $balance = idos_token_bridge.balance($address);
    } else if $token == 'USDC' {
        $balance = usdc_token_bridge.balance($address);
    } else {
        ERROR('invalid token');
    }

    RETURN $balance;
};

CREATE OR REPLACE ACTION get_wallet_with_balance($token TEXT, $minimum_balance NUMERIC(78,0)) PUBLIC VIEW RETURNS (wallet_address TEXT) {
    IF $token IS NULL { ERROR('invalid token'); }
    IF $token != 'IDOS' AND $token != 'USDC' { ERROR('invalid token'); }
    IF $minimum_balance IS NULL { ERROR('minimum balance is required'); }
    IF $minimum_balance < 0::NUMERIC(78,0) { ERROR('minimum balance cannot be negative'); }

    $evm_addresses TEXT[];
    IF !has_profile(@caller) {
        if is_evm_address(@caller) {
            $evm_addresses = array_append($evm_addresses, @caller);
        } else {
            FOR $row IN SELECT payer FROM caller_payers WHERE address = @caller {
                $evm_addresses = array_append($evm_addresses, $row.payer);
            }
        }
    } ELSE {
        FOR $row IN get_wallets() {
            IF $row.wallet_type == 'EVM' {
                $evm_addresses = array_append($evm_addresses, $row.address);
            }
        }
    }

    $balance NUMERIC(78,0);
    FOR $address IN ARRAY $evm_addresses {
        $balance = check_balance($address, $token);

        IF $balance >= $minimum_balance {
            RETURN $address;
        }
    }

    return null;
};

CREATE OR REPLACE ACTION get_owned_wallet_with_balance($token TEXT, $minimum_balance NUMERIC(78,0)) PRIVATE VIEW RETURNS (wallet_address TEXT) {
    IF $token IS NULL { ERROR('invalid token'); }
    IF $token != 'IDOS' AND $token != 'USDC' { ERROR('invalid token'); }
    IF $minimum_balance IS NULL { ERROR('minimum balance is required'); }
    IF $minimum_balance < 0::NUMERIC(78,0) { ERROR('minimum balance cannot be negative'); }

    $evm_addresses TEXT[];
    IF is_evm_address(@caller) {
        $evm_addresses = array_append($evm_addresses, @caller);
    }

    FOR $row IN get_wallets() {
        IF $row.wallet_type == 'EVM' {
            $evm_addresses = array_append($evm_addresses, $row.address);
        }
    }

    $balance NUMERIC(78,0);
    FOR $address IN ARRAY $evm_addresses {
        $balance = check_balance($address, $token);

        IF $balance >= $minimum_balance {
            RETURN $address;
        }
    }

    RETURN null;
};

-- @generator.description "Request a withdrawal of all tokens from idOS to user's EVM wallet"
CREATE OR REPLACE ACTION request_withdrawal($token TEXT) PUBLIC {
    capture_gas(0::NUMERIC(6,2));

    $evm_address := get_owned_wallet_with_balance($token, 1::NUMERIC(78,0));
    if $evm_address is null {
        ERROR('no wallet with balance found');
    }
    $balance := check_balance($evm_address, $token);

    -- we use lock_admin()+issue() because bridge() is tied to @caller
    IF $token == 'IDOS' {
        idos_token_bridge.lock_admin($evm_address, $balance);
        idos_token_bridge.issue($evm_address, $balance);
    } ELSE IF $token == 'USDC' {
        usdc_token_bridge.lock_admin($evm_address, $balance);
        usdc_token_bridge.issue($evm_address, $balance);
    } ELSE {
        ERROR('invalid token');
    }
};

CREATE OR REPLACE ACTION from_human_units($amount NUMERIC(6,2)) PRIVATE VIEW RETURNS(new_amount NUMERIC(78,0)) {
    $new_amount := ($amount * 100::NUMERIC(6,2))::NUMERIC(78,0);

    RETURN $new_amount * 10000000000000000::NUMERIC(78,0);
};

-- FaceSign should not be able to call this
CREATE OR REPLACE ACTION get_allowance() PUBLIC VIEW RETURNS (gas_allowance NUMERIC(78,0)) {
    $caller_user_id := caller_user_id();
    RETURN SELECT users.gas_allowance FROM users
        WHERE users.id = $caller_user_id;
};

-- FaceSign should not be able to call this
-- @generator.description "Update gas allowance for the caller"
CREATE OR REPLACE ACTION update_allowance($amount NUMERIC(78,0)) PRIVATE {
    $caller_user_id := caller_user_id();
    UPDATE users SET gas_allowance=$amount
        WHERE users.id = $caller_user_id;
};

-- @generator.description "Capture gas cost from the caller"
CREATE OR REPLACE ACTION capture_gas($amount_human NUMERIC(6,2)) PRIVATE {
    IF $amount_human IS NULL { ERROR('amount is required'); }
    IF $amount_human < 0::NUMERIC(6,2) { ERROR('amount cannot be negative'); }

    $amount := from_human_units($amount_human);
    IF $amount == 0::NUMERIC(78,0) { RETURN; }

    IF has_profile(@caller) {
        $allowance NUMERIC(78,0) := get_allowance();

        update_allowance(greatest($allowance - $amount, 0::NUMERIC(78, 0)));

        $amount = greatest($amount - $allowance, 0::NUMERIC(78,0));
    }

    IF $amount == 0::NUMERIC(78,0) { RETURN; }

    $evm_address := get_wallet_with_balance('IDOS', $amount);
    if $evm_address is null {
        ERROR('no wallet with balance found');
    }
    idos_token_bridge.lock_admin($evm_address, $amount);
};

CREATE OR REPLACE ACTION get_issuer_fee($credential_id UUID) PUBLIC VIEW RETURNS (issuer_fee NUMERIC(78,0)) {
    FOR $row IN SELECT issuer_fee FROM credentials WHERE id = $credential_id {
        RETURN $row.issuer_fee;
    }

    error('credential not found');
};

-- @generator.description "Capture fee from the credentials"
CREATE OR REPLACE ACTION capture_fee($credential_id UUID) PRIVATE {
    $fee := get_issuer_fee($credential_id);
    IF $fee < 0::NUMERIC(78,0) { ERROR('amount cannot be negative'); }

    $amount := ($fee * 125::NUMERIC(78,0)) / 100::NUMERIC(78,0);
    IF $amount == 0::NUMERIC(78,0) { RETURN; }

    $evm_address := get_wallet_with_balance('USDC', $amount);
    if $evm_address is null {
        ERROR('no wallet with balance found');
    }

    usdc_token_bridge.lock_admin($evm_address, $amount);
};

-- @generator.description "Request a withdrawal of all tokens from idOS to specified EVM address"
CREATE OR REPLACE ACTION request_balance_withdrawal($token TEXT, $evm_address_to TEXT) OWNER PUBLIC {
    IF $token == 'IDOS' {
        _, _, _, _, _, $balance, _, _, _ := idos_token_bridge.info();
        IF $balance == 0::NUMERIC(78,0) { RETURN; }
        idos_token_bridge.issue($evm_address_to, $balance);
    } ELSE IF $token == 'USDC' {
        _, _, _, _, _, $balance, _, _, _ := usdc_token_bridge.info();
        IF $balance == 0::NUMERIC(78,0) { RETURN; }
        usdc_token_bridge.issue($evm_address_to, $balance);
    } ELSE {
        ERROR('invalid token');
    }
}
