#!/usr/bin/env perl

use utf8;
use strict;
use warnings;
BEGIN {
    $ENV{DBIX_CONFIG_DIR} = "t";
    $ENV{EMAIL_SENDER_TRANSPORT} = 'Test';
};

use Test::More tests => 104;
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
        is_deeply($records, $current) or die;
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
                                                              logger => sub { diag @_ },
                                                             );
    my $altered_records = $csx->get_records(catfile(t => files => 'catalog-sample-altered.csv'));
    diag Dumper($altered_records);
    is_deeply($altered_records, $current) or die;
    my $file = catfile(t => files => 'catalog-sample-altered.csv');
    $csx->create_revisions_from_file($file,
                                     {
                                      logger => sub { diag @_ },
                                     });
    $mech->get_ok('/logout');
    foreach my $r (@$current) {
        $mech->get_ok('/library/' . $r->{uri});
    }
    $csx->create_revisions_from_file($file,
                                     {
                                      logger => sub { diag @_ },
                                     });
    while (my $j = $site->jobs->dequeue) {
        $j->dispatch_job;
        diag $j->logs;
    }
    sleep 1;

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
    sleep 1;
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
    $csx->create_revisions_from_file($file,
                                     {
                                      logger => sub { diag @_ },
                                     });
    sleep 1;

    while (my $j = $site->jobs->dequeue) {
        $j->dispatch_job;
        diag $j->logs;
    }

    $mech->get_ok('/oai-pmh?verb=ListRecords&metadataPrefix=marc21&set=web');
    $content = $mech->content;
    diag $content;
    foreach my $str (@lacking) {
        unlike $content, qr{\Q$str\E}, "$str not present" or die;
    }
    foreach my $str (@expected) {
        like $content, qr{\Q$str\E}, "$str is present" or die;
    }
    $mech->get_ok('/oai-pmh?verb=GetRecord&metadataPrefix=marc21&identifier=oai:0biblioentry0.amusewiki.org:/library/author-author-e');
    $mech->content_lacks('<header status="deleted">');
    diag $mech->content;
    my $oai = $site->oai_pmh_records->search({ identifier => '/library/author-author-en' })->first;
    ok $oai->title_id, "OAI record has still the title ID";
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
    $rev = $site->create_new_text({
                                   title => 'this is another test',
                                   isbn => '12341234',
                                   no_muse_body => 1,
                                   authors => 'Pippo',
                                   $anx->html_form_name => 'This is the material description',
                                  }, 'text');
    $rev->commit_version;
    $rev->publish_text;
}
foreach my $exp ([ author => 'Test&gt;, Me' ],
                 [ author => '&lt;Testxx, me&gt;' ],
                 [ topic => 'Pizza, More' ],
                ) {
    ok $site->categories->by_type($exp->[0])->search({ name => $exp->[1] })->count, "$exp->[1] found";
}
{
    my $indexes = $site->static_indexes_generator;
    my $titles = $indexes->create_titles;
    diag Dumper($titles);
    $site->generate_static_indexes(sub { diag @_ });
    while (my $j = $site->jobs->dequeue) {
        $j->dispatch_job;
        diag $j->logs;
    }
    my $produced = $indexes->output_file->slurp_utf8;
    like $produced, qr{This is the material description};
    like $produced, qr{/annotations/blob/text/this-is-another-test};
}
