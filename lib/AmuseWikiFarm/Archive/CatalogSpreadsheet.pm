package AmuseWikiFarm::Archive::CatalogSpreadsheet;

use utf8;
use strict;
use warnings;
use Moo;
use Types::Standard qw/Object Str ArrayRef CodeRef/;
use Spreadsheet::ParseXLSX;
use Spreadsheet::ParseExcel;
use Text::CSV;
use Data::Dumper::Concise;
use AmuseWikiFarm::Utils::Amuse;
use AmuseWikiFarm::Utils::Paths;
use AmuseWikiFarm::Log::Contextual;
use File::Copy qw/copy/;

has site => (is => 'ro', required => 1, isa => Object);
has specification => (is => 'ro', required => 0, isa => ArrayRef);
has logger => (is => 'ro', isa => CodeRef, default => sub { sub {} });

sub parse_file {
    my ($self, $file) = @_;
    return [];
}

sub get_records {
    my ($self, $file) = @_;
    my $out;
    if ($file =~ m/\.csv\z/i) {
        $out = $self->_get_records_csv($file);
    }
    elsif ($file =~ m/\.xls\z/i) {
        $out = $self->_get_records_excel(Spreadsheet::ParseExcel->new, $file);
    }
    elsif ($file =~ m/\.xlsx\z/i) {
        $out = $self->_get_records_excel(Spreadsheet::ParseXLSX->new, $file);
    }
    # $self->logger->(Dumper($out));
    my $specification = $self->specification;
    my $site_specification = $self->site->spreadsheet_catalog_specification;
    unless ($specification) {
        $specification = $self->site->spreadsheet_catalog_specification;
        # if coming from user input, it's already set.
        $_->{column} = $_->{name} for @$specification;
    }
    my %map;
  SPEC:
    foreach my $spec (@$specification) {
        if (my $mapped = $spec->{column}) {
            if ($spec->{is_annotation}
                and $spec->{data}
                and $spec->{data}->{annotation_type}
                and $spec->{data}->{annotation_type} eq 'file') {
                # skip the files, we can't really updload them with CSV
                next SPEC;
            }
            $map{$mapped} ||= [];
            push @{$map{$mapped}}, $spec->{name};
        }
    }
    my %sitesep = map { $_->{name} => $_->{separator} } grep { $_->{separator} } @$site_specification;
    my %sheetsep = map { $_->{name} => $_->{separator} } grep { $_->{separator} } @$specification;
    my @converted;
    # $self->logger->(Dumper(\%map));
    foreach my $r (@$out) {
        my %row;
        foreach my $mapped (keys %map) {
            foreach my $field (@{$map{$mapped}}) {
                my $value = $r->{$mapped} // '';
                if ($value and $sheetsep{$field} and $sitesep{$field} and $sheetsep{$field} ne $sitesep{$field}) {
                    my $sep = $sheetsep{$field};
                    $value = join("$sitesep{$field} ", split(/\s*\Q$sep\E\s*/, $value))
                      . $sitesep{$field};
                }
                $row{$field} = $value;
            }
        }
        if (defined $row{title} and $row{title} =~ m/\w/) {
            push @converted, \%row;
        }
    }
    $out = \@converted;
    return $out;
}

sub _get_records_csv {
    my ($self, $file) = @_;
    # first see if there's a BOM
    open (my $fh, '<:encoding(UTF-8)', "$file") or die "Cannot open $file";
    # read the first line and reset the position
    my $first = <$fh>;
    seek $fh, 0, 0;
    # strip the BOM
    if ($first =~ /\A\x{feff}/) {
        seek $fh, 3, 0;
    }
    my $csv = Text::CSV->new({
                              binary => 1,
                              auto_diag => 2,
                             });
    my $header = $csv->getline($fh);
    $csv->column_names(@$header);
    my @records;
    while (my $r = $csv->getline_hr($fh)) {
        push @records, $r;
    }
    close $fh;
    return \@records;
}

sub _get_records_excel {
    my ($self, $parser, $file) = @_;
    my $wb = $parser->parse("$file") or die "Cannot parse $file";
    my @records;
    foreach my $ws ($wb->worksheets) {
        my ($row_min, $row_max) = $ws->row_range;
        my ($col_min, $col_max) = $ws->col_range;
        my @header;
        foreach my $col ($col_min .. $col_max) {
            if (my $cell = $ws->get_cell($row_min, $col)) {
                push @header, $cell->value;
            }
            else {
                push @header, '';
            }
        }
        next unless @header;
        $row_min++;
        foreach my $row ($row_min .. $row_max) {
            my %rec;
            my $i = 0;
            foreach my $col ($col_min .. $col_max) {
                if (my $cell = $ws->get_cell($row, $col)) {
                    $rec{$header[$i]} = $cell->value;
                }
                else {
                    $rec{$header[$i]} = '';
                }
                $i++;
            }
            push @records, \%rec;
        }
    }
    return \@records;
}

sub create_revisions_from_file {
    my ($self, $file, $opts) = @_;
    $opts ||= {};
    my $logger = $opts->{logger} || sub {};
    my $now = DateTime->now;
    my $site = $self->site;
    my %current = map { $_->{uri} => $_ } @{$site->get_spreadsheet_catalog_records};
    my @revs;
  RECORD:
    foreach my $rec (@{$self->get_records($file)}) {
        if ($rec->{uri}) {
            if (my $existing = $current{$rec->{uri}}) {
                my $actual_update = 0;
              ATTRIBUTE:
                foreach my $k (keys %$existing) {
                    if (exists $rec->{$k}) {
                        if (($rec->{$k} // '') ne ($existing->{$k} // '')) {

                            # special case, pubdate. A blank field
                            # should not mean to update it and null it
                            # out, as it can't be nulled out anyway.

                            if ($k eq 'pubdate' and !$rec->{$k}) {
                                next ATTRIBUTE;
                            }
                            Dlog_debug {
                                sprintf("Detected change on %s: %s from %s to %s",
                                        $rec->{uri},
                                        $k,
                                        $existing->{$k} // '',
                                        $rec->{$k} // '',
                                       )
                            };
                            $actual_update++;
                        }
                    }
                }
                if ($actual_update) {
                    Dlog_debug { "Changed record is $_" } $rec;
                }
                else {
                    $logger->("Skipping $rec->{uri}, no changes\n");
                    next RECORD;
                }
            }
        }
        my ($rev, $error) = $site->create_new_text({
                                                    %$rec,
                                                    no_muse_body => 1,
                                                   }, 'text');
        if ($rev) {
            push @revs, $rev;
        }
        else {
            $logger->("Failure importing record: $error " . Dumper($rec))
        }
    }
    my $git = $self->site->git;
    my @todo;
    foreach my $rev (@revs) {
        my %files = $rev->destination_paths;
        foreach my $src (keys %files) {
            my $target = $files{$src};
            if ($target =~ m/\.muse$/) {
                if (-f $src) {
                    if (copy($src, $target)) {
                        if ($git) {
                            $git->add($target);
                        }
                        push @todo, $target;
                        $rev->update({ status => 'published' });
                    }
                    else {
                        $logger->("Cannot copy $src to $target $!");
                    }
                }
                else {
                    $logger->("$src does not exist");
                }
            }
        }
    }
    if ($git and $git->status->get('indexed')) {
        $git->commit({ message => "CSV Import" });
    }
    $site->sync_remote_repo;
    $site->compile_and_index_files(\@todo, $logger);
}

1;
