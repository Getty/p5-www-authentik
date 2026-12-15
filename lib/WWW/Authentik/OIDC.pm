package WWW::Authentik::OIDC;

# ABSTRACT: OpenID Connect against one authentik application

use Moo;
with 'WWW::Authentik::Role::HTTP';
use Crypt::JWT qw( decode_jwt );
use Types::Standard qw( ArrayRef CodeRef InstanceOf Int Str );
use URI;
use WWW::Authentik::Error::Validation;
use namespace::autoclean;

our $VERSION = '0.002';

=synopsis

    my $oidc = WWW::Authentik->new( base_url => $url, application => 'my-app' )->oidc;

    my $claims = $oidc->verify_token( $jwt, type => 'access' );
    my $tokens = $oidc->client_credentials_token( client_id => $id, client_secret => $secret, scope => 'openid' );

    # give the client id once and every verify_token checks the audience
    my $safe = WWW::Authentik->new( base_url => $url, application => 'my-app', client_id => $id )->oidc;

=description

The OpenID Connect side of one application: discovery, the signing keys,
token verification, and the token endpoint in the grant types authentik
offers.

Endpoints come from the application's discovery document, fetched once and
kept. Only discovery, the keys and the end-session endpoint live under the
application slug; the token, userinfo, introspection, revocation and device
endpoints are shared by the whole instance, and the discovery document names
them.

An error from the token endpoint is a L<WWW::Authentik::Error::API> whose
C<oauth_error> carries the OAuth code, so a device-flow poll can tell
C<authorization_pending> from a real failure.

A token endpoint that redirects, or that answers without a token, is an
error as well. It names the method, the path and the status, so a
C<base_url> that points at a proxy or at the wrong scheme is told apart
from a token that was refused.

There is no direct grant for a normal user: authentik's C<grant_type=password>
is the same door as C<client_credentials> with a username, and it only opens
for a service account with an app-password token. A login as a person goes
through the flow executor, which is not part of this distribution.

=cut

has application_url => (
  is       => 'ro',
  isa      => Str,
  required => 1
);

=attr application_url

Required. C<< <base_url>/application/o/<slug> >>, without a trailing slash.

=cut

has ua => (
  is       => 'ro',
  isa      => InstanceOf['LWP::UserAgent'],
  required => 1
);

=attr ua

Required. The L<LWP::UserAgent> to use.

=cut

has client_id => (
  is        => 'ro',
  isa       => Str,
  predicate => 'has_client_id'
);

=attr client_id

The client id of this application's provider. When it is set, L</verify_token>
checks it as the audience unless the caller names another one. Setting it is
the simple way to be safe on an instance whose providers issue tokens under a
shared issuer; see L</verify_token>.

=cut

has algorithms => (
  is      => 'ro',
  isa     => ArrayRef[Str],
  default => sub { [qw( RS256 RS384 RS512 PS256 PS384 PS512 ES256 ES384 ES512 )] }
);

=attr algorithms

Signature algorithms L</verify_token> accepts. Never C<none>, never HMAC.
authentik signs with C<RS256>.

=cut

has jwks_min_age => (
  is      => 'ro',
  isa     => Int,
  default => 60
);

=attr jwks_min_age

Seconds that have to pass before L</verify_token> fetches the keys again for
a token signed with an unknown key. Default 60, so that a stream of forged
tokens does not become a stream of requests to authentik.

=cut

has now => (
  is      => 'ro',
  isa     => CodeRef,
  default => sub { sub { time } }
);

=attr now

Coderef returning the current epoch. For tests.

=cut

has discovery => (
  is       => 'lazy',
  init_arg => undef
);

sub _build_discovery {
  my ( $self ) = @_;
  my $data = $self->send_request( GET => $self->application_url.'/.well-known/openid-configuration' )->{data};
  WWW::Authentik::Error::Validation->throw( message => 'discovery for '.$self->application_url.' returned no JSON object' )
    unless ref $data eq 'HASH';
  return $data;
}

=attr discovery

The discovery document, fetched on first use and kept.

=cut

has _jwks         => ( is => 'rw', init_arg => undef );
has _jwks_fetched => ( is => 'rw', init_arg => undef );

sub endpoint {
  my ( $self, $name ) = @_;
  my $url = $self->discovery->{$name};
  WWW::Authentik::Error::Validation->throw( message => 'the discovery document of '.$self->application_url.' has no '.$name )
    unless defined $url;
  return $url;
}

=method endpoint

    my $url = $oidc->endpoint('device_authorization_endpoint');

A URL from the discovery document. Throws when it is missing.

=cut

sub issuer                 { $_[0]->endpoint('issuer') }
sub authorization_endpoint { $_[0]->endpoint('authorization_endpoint') }
sub token_endpoint         { $_[0]->endpoint('token_endpoint') }
sub userinfo_endpoint      { $_[0]->endpoint('userinfo_endpoint') }
sub introspection_endpoint { $_[0]->endpoint('introspection_endpoint') }
sub revocation_endpoint    { $_[0]->endpoint('revocation_endpoint') }
sub end_session_endpoint   { $_[0]->endpoint('end_session_endpoint') }
sub device_endpoint        { $_[0]->endpoint('device_authorization_endpoint') }
sub jwks_uri               { $_[0]->endpoint('jwks_uri') }

=method issuer

    print $oidc->issuer;   # https://id.example.org/application/o/my-app/

What authentik puts into C<iss> and what L</verify_token> checks against. With
the provider set to C<issuer_mode: global> this is the bare instance URL, not
the application address.

=method authorization_endpoint

=method token_endpoint

=method userinfo_endpoint

=method introspection_endpoint

=method revocation_endpoint

=method end_session_endpoint

=method device_endpoint

=method jwks_uri

The endpoints out of the discovery document.

=cut

sub jwks {
  my ( $self, %opt ) = @_;
  if ( $opt{force_refresh} || !$self->_jwks ) {
    my $url    = $self->jwks_uri;
    my $result = $self->send_request( GET => $url );
    my $data   = $result->{data};
    # an answer that carries no keys is a page from something in front of
    # authentik, not an empty key set. Caching it would throw every token
    # away later with a key lookup error
    $self->api_error_class->throw(
      message     => 'GET '.$url.' answered '.$result->{status}.' without keys',
      http_status => $result->{status},
      api_message => 'the JWKS answer carries no keys',
    ) unless ref $data eq 'HASH' && ref $data->{keys} eq 'ARRAY';
    $self->_jwks($data);
    $self->_jwks_fetched( $self->now->() );
  }
  return $self->_jwks;
}

=method jwks

    my $keys = $oidc->jwks;
    my $keys = $oidc->jwks( force_refresh => 1 );

The application's public signing keys, kept after the first fetch.

An answer that carries no keys is an error: it names the method, the URL
and the status, and nothing is cached. A token is never rejected because of
it.

=cut

sub issuer_names_the_application {
  my ( $self ) = @_;
  return $self->issuer eq $self->application_url.'/' ? 1 : 0;
}

sub verify_token {
  my ( $self, $token, %opt ) = @_;
  WWW::Authentik::Error::Validation->throw( message => 'verify_token needs a token' )
    unless defined $token && length $token;
  WWW::Authentik::Error::Validation->throw( message => "verify_token: type must be 'access' or 'id'" )
    if defined $opt{type} && $opt{type} ne 'access' && $opt{type} ne 'id';
  my $audience = exists $opt{audience} ? $opt{audience}
    : $self->has_client_id            ? $self->client_id
    :                                   undef;
  # Every provider of one authentik signs with the same key, so the issuer is
  # all that separates two applications - and with issuer_mode: global it is
  # the bare instance URL, the same for all of them. Then only the audience
  # tells them apart, and verifying without one would accept any token the
  # instance ever issued.
  WWW::Authentik::Error::Validation->throw( message => 'verify_token cannot tell this application apart: '
    .'the provider issues tokens as "'.$self->issuer.'", which does not name the application, so a token '
    .'of any other application of this authentik would pass. Give an audience, set client_id on the client, '
    .'or say any_audience => 1 if you really mean to accept them all.' )
    if !defined $audience && !$opt{any_audience} && !$self->issuer_names_the_application;
  my %check = (
    token          => $token,
    verify_iss     => $self->issuer,
    verify_exp     => 1,
    accepted_alg   => $self->algorithms,
    decode_payload => 1,
    defined $audience ? ( verify_aud => $audience ) : ()
  );
  # the keys are fetched out of the try block: an answer of the JWKS that
  # carries no keys is a problem of the instance, not a reason to call the
  # token bad
  my $keys = $self->jwks;
  my $claims = eval { decode_jwt( %check, kid_keys => $keys ) };
  my $error  = $@;
  # a key authentik rotated in since the keys were fetched: fetch them again,
  # but only for that reason and not more often than jwks_min_age allows
  if ( !$claims && $error =~ /kid_keys lookup failed/ && $self->now->() - ( $self->_jwks_fetched // 0 ) >= $self->jwks_min_age ) {
    $keys   = $self->jwks( force_refresh => 1 );
    $claims = eval { decode_jwt( %check, kid_keys => $keys ) };
    $error  = $@;
  }
  $self->_reject( $error =~ s/ at \S+ line \d+.*//sr ) unless $claims;
  if ( defined $opt{type} ) {
    my $looks_like_access = exists $claims->{scope} ? 1 : 0;
    $self->_reject('not an access token: it carries no scope claim')
      if $opt{type} eq 'access' && !$looks_like_access;
    $self->_reject('not an ID token: it carries a scope claim')
      if $opt{type} eq 'id' && $looks_like_access;
  }
  return $claims;
}

sub _reject {
  my ( $self, $why ) = @_;
  WWW::Authentik::Error::Validation->throw( message => 'token rejected: '.$why );
}

=method issuer_names_the_application

True when the issuer out of the discovery document is this application's own
address, which is what C<issuer_mode: per_provider> gives. False under
C<issuer_mode: global>, where every provider of the instance issues tokens
under the bare instance URL.

=method verify_token

    my $claims = $oidc->verify_token( $jwt );
    my $claims = $oidc->verify_token( $jwt, audience => $client_id, type => 'access' );

Checks signature, issuer and expiry, and the audience. Returns the claims, or
throws a L<WWW::Authentik::Error::Validation> saying why the token was
rejected. When the signing key is unknown the keys are fetched again, at most
once per L</jwks_min_age>.

B<The audience is what separates two applications of one authentik.> Every
provider of an instance signs with the same key, so the issuer is the only
other thing that could tell them apart — and with C<issuer_mode: global> the
issuer is the bare instance URL, the same for all of them. Verifying without
an audience on such an instance would accept any token it ever issued, so
this method refuses to do it: give C<audience>, set L</client_id> on the
client so it is used by itself, or pass C<< any_audience => 1 >> to say that
accepting every application of this authentik is what you meant. Under the
default C<issuer_mode: per_provider> the issuer already names the
application, and an audience is then optional.

C<type> is a B<heuristic>, and a weak one. authentik signs ID tokens and
access tokens the same way and puts no C<typ> into the JOSE header: both are
C<RS256> JWTs with C<"typ": "JWT">. The only reliable difference observed is
that an access token carries a C<scope> claim and an ID token does not. So
C<< type => 'access' >> rejects a token without C<scope>, C<< type => 'id' >>
rejects one with it, and neither is a cryptographic distinction. Without
C<type> the kind of token is not checked at all. Where it matters that a
token was meant for a particular API, check C<audience>.

=cut

sub userinfo {
  my ( $self, $access_token ) = @_;
  WWW::Authentik::Error::Validation->throw( message => 'userinfo needs an access token' )
    unless defined $access_token && length $access_token;
  return $self->send_request( GET => $self->userinfo_endpoint, bearer => $access_token )->{data};
}

=method userinfo

    my $info = $oidc->userinfo($access_token);

The claims authentik gives out for this token. A token it does not accept is
a L<WWW::Authentik::Error::API> with status 401 and C<oauth_error>
C<invalid_token>, read out of the C<WWW-Authenticate> header, because the
body is empty.

=cut

sub introspect {
  my ( $self, $token, %client ) = @_;
  return $self->_token_call( $self->introspection_endpoint,
    { token => $token, defined $client{token_type_hint} ? ( token_type_hint => $client{token_type_hint} ) : () }, %client )->{data} // {};
}

=method introspect

    my $state = $oidc->introspect( $token, client_id => $id, client_secret => $secret );

Needs a confidential client. An access token and a refresh token both come
back with C<< active => true >> and their claims; anything else, including a
token the client is not allowed to see, is C<< { active => false } >> with
status 200.

C<token_type_hint> (C<access_token> or C<refresh_token>) tells authentik which
kind of token to look for first.

=cut

sub revoke {
  my ( $self, $token, %client ) = @_;
  $self->_token_call( $self->revocation_endpoint,
    { token => $token, defined $client{token_type_hint} ? ( token_type_hint => $client{token_type_hint} ) : () }, %client );
  return 1;
}

=method revoke

    $oidc->revoke( $access_token, client_id => $id, client_secret => $secret );

Ends a token. authentik answers 200 for a token it does not know as well, so
a true return means the call went through, not that something was revoked. A
wrong client secret is a 401 C<invalid_client>. C<token_type_hint> works as
in L</introspect>.

=cut

sub client_credentials_token {
  my ( $self, %arg ) = @_;
  return $self->_grant( client_credentials => [qw( scope username password )], %arg );
}

=method client_credentials_token

    my $tokens = $oidc->client_credentials_token( client_id => $id, client_secret => $secret, scope => 'openid' );
    my $tokens = $oidc->client_credentials_token( client_id => $id, username => 'svc', password => $app_password );

The client credentials grant. With a client secret the token belongs to the
service account authentik creates for the provider
(C<< ak-<provider>-client_credentials >>). With C<username> and C<password>
it belongs to that service account, where the password is the app-password
token C<< WWW::Authentik::API->create_service_account >> handed out.

=cut

sub refresh_token {
  my ( $self, $refresh, %arg ) = @_;
  return $self->_grant( refresh_token => [qw( refresh_token scope )], %arg, refresh_token => $refresh );
}

=method refresh_token

    my $tokens = $oidc->refresh_token( $refresh, client_id => $id, client_secret => $secret );

authentik rotates refresh tokens: the answer carries a new one and the old
one is dead. Asking for fewer scopes than were granted is an
C<invalid_scope>. The claims, including C<amr> and C<auth_time>, carry over
unchanged.

=cut

sub exchange_authorization_code {
  my ( $self, %arg ) = @_;
  return $self->_grant( authorization_code => [qw( code redirect_uri code_verifier )], %arg );
}

=method exchange_authorization_code

    my $tokens = $oidc->exchange_authorization_code( code => $code, redirect_uri => $uri,
      client_id => $id, client_secret => $secret );

A code can be exchanged once; the second try is an C<invalid_grant>. Give
C<code_verifier> when the authorization request carried a C<code_challenge>
(PKCE).

=cut

sub device_authorization {
  my ( $self, %arg ) = @_;
  return $self->_token_call( $self->device_endpoint,
    { defined $arg{scope} ? ( scope => $arg{scope} ) : () }, %arg )->{data} // {};
}

=method device_authorization

    my $start = $oidc->device_authorization( client_id => $id, scope => 'openid' );

Starts a device flow: C<device_code>, C<user_code>, C<verification_uri>,
C<verification_uri_complete>, C<expires_in> and C<interval>. The brand needs
a C<flow_device_code> for a person to be able to approve it.

=cut

sub device_token {
  my ( $self, %arg ) = @_;
  return $self->_grant( 'urn:ietf:params:oauth:grant-type:device_code' => ['device_code'], %arg );
}

=method device_token

    my $tokens = eval { $oidc->device_token( device_code => $start->{device_code},
      client_id => $id, client_secret => $secret ) };
    # $@->oauth_error eq 'authorization_pending' while nobody has approved

One poll of the device flow; the loop is the caller's. authentik answers
C<authorization_pending> however fast the polling is and never
C<slow_down>, and an expired or already used code is an C<invalid_grant>.

=cut

sub authorization_url {
  my ( $self, %arg ) = @_;
  WWW::Authentik::Error::Validation->throw( message => 'authorization_url needs a client_id' ) unless defined $arg{client_id};
  WWW::Authentik::Error::Validation->throw( message => 'authorization_url needs a redirect_uri' ) unless defined $arg{redirect_uri};
  my $uri = URI->new( $self->authorization_endpoint );
  $uri->query_form(
    response_type => $arg{response_type} // 'code',
    map { $_ => $arg{$_} } grep { defined $arg{$_} }
      qw( client_id redirect_uri scope state nonce prompt max_age acr_values
          code_challenge code_challenge_method response_mode )
  );
  return $uri->as_string;
}

=method authorization_url

    my $url = $oidc->authorization_url( client_id => $id, redirect_uri => $uri,
      scope => 'openid email', state => $state, nonce => $nonce );

The address a browser is sent to. C<client_id> and C<redirect_uri> are
needed. C<response_type> defaults to C<code>; C<scope>, C<state>, C<nonce>,
C<prompt>, C<max_age>, C<acr_values>, C<code_challenge>,
C<code_challenge_method> and C<response_mode> are added to the address when
given. This distribution does not follow it:
without a session authentik answers 302 into its own flow interface, and
driving that is a browser's job, or the flow executor's.

=cut

sub _grant {
  my ( $self, $type, $fields, %arg ) = @_;
  my $url    = $self->token_endpoint;
  my $result = $self->_token_call( $url,
    { grant_type => $type, map { $_ => $arg{$_} } grep { defined $arg{$_} } @$fields }, %arg );
  my $data = $result->{data};
  # a token endpoint that answers without a token: a proxy's page, a portal
  # in front of it. The caller would send an empty Bearer and find out much
  # later, somewhere else.
  $self->api_error_class->throw(
    message     => 'POST '.$url.' answered '.$result->{status}.' without an access_token',
    http_status => $result->{status},
    api_message => 'no access_token in the answer',
  ) unless ref $data eq 'HASH' && $data->{access_token};
  return $data;
}

sub _token_call {
  my ( $self, $url, $form, %arg ) = @_;
  WWW::Authentik::Error::Validation->throw( message => 'a client_id is needed' ) unless defined $arg{client_id};
  my %form = (
    %$form,
    client_id => $arg{client_id},
    defined $arg{client_secret} ? ( client_secret => $arg{client_secret} ) : ()
  );
  my $result = $self->send_request( POST => $url, form => \%form );
  # the user agent follows no redirect, and the token endpoint never answers
  # one itself: a 3xx means something in front of authentik took the request,
  # and no token came back
  $self->api_error_class->throw(
    message     => 'POST '.$url.' was redirected: '.$result->{status}
      .( defined $result->{location} ? ' to '.$result->{location} : '' )
      .' - check base_url',
    http_status => $result->{status},
    api_message => 'redirected'.( defined $result->{location} ? ' to '.$result->{location} : '' ),
  ) if $result->{status} >= 300;
  return $result;
}

1;
