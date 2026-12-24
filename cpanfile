requires 'perl', '5.014';
requires 'Crypt::JWT', '0.030';   # string verify_iss/verify_aud (0.029), PS* with a JWKS key
requires 'HTTP::Message';
requires 'JSON::MaybeXS', '1.004000';
requires 'LWP::Protocol::https';
requires 'LWP::UserAgent', '6.33';
requires 'Moo';
requires 'Type::Tiny';
requires 'Types::Standard';
requires 'URI';
requires 'namespace::autoclean', '0.16';

on test => sub {
    requires 'CryptX';
    requires 'Test::More', '0.96';
};
