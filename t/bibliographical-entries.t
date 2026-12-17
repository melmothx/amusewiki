#!/usr/bin/env perl

use utf8;
use strict;
use warnings;
BEGIN {
    $ENV{DBIX_CONFIG_DIR} = "t";
    $ENV{EMAIL_SENDER_TRANSPORT} = 'Test';
};

use Test::More tests => 106;
use AmuseWikiFarm::Schema;
use File::Spec::Functions qw/catfile catdir/;
use lib catdir(qw/t lib/);
use AmuseWiki::Tests qw/create_site/;
use Test::WWW::Mechanize::Catalyst;
use Data::Dumper::Concise;
use AmuseWikiFarm::Archive::CatalogSpreadsheet;
my $builder = Test::More->builder;
binmode $builder->output,         ":utf8";
binmode $builder->failure_output, ":utf8";
binmode $builder->todo_output,    ":utf8";

my $schema = AmuseWikiFarm::Schema->connect('amuse');
my $site = create_site($schema, '0biblioentry0');
my $mech = Test::WWW::Mechanize::Catalyst->new(catalyst_app => 'AmuseWikiFarm',
                                               host => $site->canonical);
ok ($site);
diag Dumper($site->spreadsheet_catalog_specification);
$mech->get('/console/upload-catalog-spreadsheet');
is $mech->status, 401;
ok $mech->submit_form(with_fields => { __auth_user => 'root', __auth_pass => 'root' }), "Logged in";
$mech->get_ok('/console/upload-catalog-spreadsheet');
$mech->get_ok('/console/download-catalog-spreadsheet');
diag $mech->content;


# we want an export/import here. So they do the first upload with
# their sheet and they can get it back converted. Also good for
# backup.

my $cs = AmuseWikiFarm::Archive::CatalogSpreadsheet->new(site => $site);
ok $cs;

my $current;
foreach my $ext (qw/csv xls xlsx/) {
    my $records = $cs->get_records(catfile(t => files => 'catalog-sample.' . $ext));
    ok $records->[0]->{title} or die Dumper($records) . " Missing title in records";
    if ($current) {
        is_deeply($records, $current);
    }
    else {
        diag Dumper($records);
    }
    $current = $records;
}

{
    my $specification = $site->spreadsheet_catalog_specification;
    foreach my $spec (@$specification) {
        if ($spec->{name} =~ /title/) {
            $spec->{column} = 'x' . $spec->{name};
        }
        else {
            $spec->{column} = $spec->{name};
        }
        if ($spec->{separator}) {
            $spec->{separator} = '|';
        }
    }
    diag Dumper($specification);
    my $csx = AmuseWikiFarm::Archive::CatalogSpreadsheet->new(site => $site,
                                                              specification => $specification,
                                                             );
    diag Dumper($current);
    is_deeply $csx->get_records(catfile(t => files => 'catalog-sample-altered.csv')), $current;
    my $file = catfile(t => files => 'catalog-sample-altered.csv');
    my $bulk = $csx->create_revisions_from_file($file,
                                                {
                                                 logger => sub { diag @_ },
                                                });
    ok $bulk;
    my $total_jobs = $bulk->jobs->count;
    while (my $j = $site->jobs->dequeue) {
        $j->dispatch_job;
        diag $j->logs;
    }
    $mech->get_ok('/logout');
    foreach my $r (@$current) {
        $mech->get_ok('/library/' . $r->{uri});
    }
    $bulk = $csx->create_revisions_from_file($file,
                                             {
                                              logger => sub { diag @_ },
                                             });
    ok $bulk;
    is $bulk->jobs->count, $total_jobs, "Reimport the sheet spawned same number of jobs";
    while (my $j = $site->jobs->dequeue) {
        $j->dispatch_job;
        diag $j->logs;
    }
    # now we pick one and add some text, another and we add an
    # attachment. Now the reimport would fail on those.
    my ($t1, $t2, $t3) = $site->titles->search(undef, { rows => 3 })->all;
    my @lacking;
    my @expected = map { $_->full_uri } ($t1, $t2, $t3);
    {
        my $rev = $t1->new_revision;
        my $got = $rev->add_attachment(catfile(qw/t files shot.pdf/));
        $rev->edit("#attach $got->{attachment}\n" . $rev->muse_body);
        $rev->commit_version;
        $rev->publish_text;
        my $att = $t1->discard_changes->attachments->first;
        $att->edit(title_muse => 'Test Attachment');
        push @expected, $att->full_uri;
        push @lacking, map { $t1->full_uri . $_ } ('.tex', '.epub', '.muse', '.zip');
    }
    {
        my $rev = $t2->new_revision;
        $rev->edit($rev->muse_body . "\n\nTest Body\n");
        $rev->commit_version;
        $rev->publish_text;
        push @expected, map { $t2->full_uri . $_ } ('.tex', '.epub', '.muse', '.zip');
    }
    {
        my $rev = $t3->new_revision;
        my $got = $rev->add_attachment(catfile(qw/t files shot.pdf/));
        $rev->edit("#attach $got->{attachment}\n" . $rev->muse_body);
        $rev->commit_version;
        $rev->publish_text;
        push @lacking, map { $t3->full_uri . $_ } ('.tex', '.epub', '.muse', '.zip');
        # even attachment without a description will get the entry
        push @expected, $t3->discard_changes->attachments->first->full_uri;
    }
    while (my $j = $site->jobs->dequeue) {
        $j->dispatch_job;
        diag $j->logs;
    }
    $mech->get_ok('/oai-pmh?verb=ListRecords&metadataPrefix=marc21&set=web');
    my $content = $mech->content;
    foreach my $str (@lacking) {
        unlike $content, qr{\Q$str\E}, "$str not present before sheet reimport" or die;
    }
    foreach my $str (@expected) {
        like $content, qr{\Q$str\E}, "$str is present before sheet reimport" or die;
    }
    $bulk = $csx->create_revisions_from_file($file,
                                             {
                                              logger => sub { diag @_ },
                                             });
    ok $bulk;
    is $bulk->jobs->count, $total_jobs - 1, "Reimport the sheet spawned 1 jobs less (the body one)";
    while (my $j = $site->jobs->dequeue) {
        $j->dispatch_job;
        diag $j->logs;
    }
    $mech->get_ok('/oai-pmh?verb=ListRecords&metadataPrefix=marc21&set=web');
    $content = $mech->content;
    foreach my $str (@lacking) {
        unlike $content, qr{\Q$str\E}, "$str not present";
    }
    foreach my $str (@expected) {
        like $content, qr{\Q$str\E}, "$str is present";
    }
}
{
    $mech->get_ok('/logout');
    $mech->get_ok('/login');
    # create a file annotation.
    my $node = $site->nodes->create({ uri => 'test' });
    my $agg = $site->create_aggregation({
                                         aggregation_name => 'Test',
                                         aggregation_uri => 'test me',
                                         titles => [ 'this-is-another-test' ],
                                        });
    my $annotation = $site->annotations->create({
                                                 annotation_name => 'blob',
                                                 annotation_type => 'file',
                                                 oai_pmh_field => 'full_uri',
                                                 active => 1,
                                                });

    my $anx = $site->annotations->create({
                                          annotation_type => 'text',
                                          annotation_name => 'materialdescription',
                                          oai_pmh_field => 'material_description',
                                          active => 1,
                                         });
    $site->site_category_types->create({
                                        category_type => 'edition',
                                        active => 1,
                                        priority => 10,
                                        name_singular => 'Edition',
                                        name_plural => 'Editions',
                                        oai_pmh_field => 'edition_statement',
                                        generate_index => 0,
                                       });
    ok $annotation->discard_changes->active;
    ok !$annotation->private;
    ok $mech->submit_form(with_fields => { __auth_user => 'root', __auth_pass => 'root' }), "Logged in";
    $mech->get_ok('/action/text/new');
    $mech->content_contains('name="' . $annotation->html_form_name);
    $mech->submit_form(with_fields => {
                                       title => 'this is another test',
                                       no_muse_body => 1,
                                       attachment => 't/files/big.jpeg',
                                       coverfile => 't/files/big.jpeg',
                                       $annotation->html_form_name => 't/files/big.jpeg',
                                       node_id => $node->node_id,
                                       $anx->html_form_name => 'This is the material description',
                                       edition => 'This is the edition statement',
                                      },
                       button => 'go',
                      );
    like $mech->uri, qr{/tasks/status/\d+};
    while (my $j = $site->jobs->dequeue) {
        $j->dispatch_job;
        diag $j->logs;
    }
    $mech->get_ok('/library/this-is-another-test?bare=1');
    $mech->content_contains('/attachments/show/t-i-this-is-another-test-1.jpg/edit');
    $mech->get_ok('/library/this-is-another-test.muse');
    $mech->content_contains('#ATTACH t-i-this-is-another-test-1.jpg');
    $mech->content_contains('#cover t-i-this-is-another-test-2.jpg');
    my $title = $site->titles->find({ uri => 'this-is-another-test' });
    is $title->nodes->count, 1;
    is $title->aggregations->count, 1;
    ok !$title->isbn;
    like $title->title_annotations->first->annotation_value,
      qr{annotations/blob/text/this-is-another-test.jpe?g};

    $mech->get('/oai-pmh?verb=GetRecord&metadataPrefix=marc21&identifier=oai:0biblioentry0.amusewiki.org:' .
               $title->full_uri);
    my $content = $mech->content;
    like $content, qr{This is the material description};
    like $content, qr{This is the edition statement};
    like $content, qr{this-is-another-test.jpe?g};
    diag $content;
    sleep 1;
    my $rev = $site->create_new_text({
                                      title => 'this is another test',
                                      isbn => '12341234',
                                      no_muse_body => 1,
                                      authors => 'Pippo',
                                     }, 'text');
    $rev->commit_version;
    $rev->publish_text;
    $mech->get_ok('/library/this-is-another-test.muse');
    $mech->content_contains('#ATTACH t-i-this-is-another-test-1.jpg');
    $mech->content_contains('#cover t-i-this-is-another-test-2.jpg');
    $title = $title->get_from_storage;
    like $title->discard_changes->title_annotations->first->annotation_value,
      qr{annotations/blob/text/this-is-another-test.jpe?g};
    is $title->nodes->count, 1;
    is $title->aggregations->count, 1;
    is $title->isbn, '12341234';
    while (my $j = $site->jobs->dequeue) {
        $j->dispatch_job;
        diag $j->logs;
    }
    sleep 1;
    $mech->get('/oai-pmh?verb=GetRecord&metadataPrefix=marc21&identifier=oai:0biblioentry0.amusewiki.org:' .
               $title->full_uri);
    $content = $mech->content;
    # file, preserved
    like $content, qr{this-is-another-test.jpe?g};
    # not present because we didn't pass them back
    unlike $content, qr{This is the material description};
    unlike $content, qr{This is the edition statement};
    like $content, qr{<setSpec>category:author:pippo</setSpec>};
    unlike $content, qr{<setSpec>category:edition};
    like $content, qr{this is another test};
    like $content, qr{12341234};
    diag $content;
}
