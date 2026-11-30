package AmuseWikiFarm::Schema::ResultSet::SiteCategoryType;

use utf8;
use strict;
use warnings;
use base 'DBIx::Class::ResultSet';

use AmuseWikiFarm::Log::Contextual;

sub active {
    my $self = shift;
    my $me = $self->current_source_alias;
    return $self->search({ "$me.active" => 1 });
}

sub ordered {
    my $self = shift;
    my $me = $self->current_source_alias;
    return $self->search(undef, { order_by => 'priority' });
}

sub with_index_page {
    my $self = shift;
    my $me = $self->current_source_alias;
    return $self->search({ "$me.generate_index" => 1 });
}

sub hri {
    my $self = shift;
    return $self->search(undef, { result_class => 'DBIx::Class::ResultClass::HashRefInflator' });
}

1;
