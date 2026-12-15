package WWW::Authentik::Error::Validation;

# ABSTRACT: Raised for wrong arguments, missing credentials and rejected tokens

use Moo;
extends 'WWW::Authentik::Error';

our $VERSION = '0.002';

=description

The arguments did not make sense, a required credential was missing, or a
token did not pass L<WWW::Authentik::OIDC/verify_token>. Mostly this is raised
before anything is sent. A few methods look something up first and raise it
when the lookup finds nothing: C<resolve>, C<ensure_binding>,
C<find_scope_mappings_by_scope>, and the discovery check of
L<WWW::Authentik::OIDC>. By then requests have been sent, and every one of
them was a read.

=cut

1;
