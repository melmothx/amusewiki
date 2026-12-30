#!perl
use utf8;
use strict;
use warnings;

BEGIN {
    $ENV{DBIX_CONFIG_DIR} = "t";
};

use Data::Dumper;
use Test::More tests => 335;
use AmuseWikiFarm::Schema;
use File::Spec::Functions qw/catfile catdir/;
use lib catdir(qw/t lib/);
use AmuseWiki::Tests qw/create_site/;
use Test::WWW::Mechanize::Catalyst;
use Path::Tiny;
use URI;

my $builder = Test::More->builder;
binmode $builder->output,         ":encoding(utf-8)";
binmode $builder->failure_output, ":encoding(utf-8)";
binmode $builder->todo_output,    ":encoding(utf-8)";
binmode STDOUT, ":encoding(UTF-8)";

my $schema = AmuseWikiFarm::Schema->connect('amuse');
my $site_id = '0annotate0';
my $site = create_site($schema, $site_id);
my $mech = Test::WWW::Mechanize::Catalyst->new(catalyst_app => 'AmuseWikiFarm',
                                               host => $site->canonical);

my $root = Test::WWW::Mechanize::Catalyst->new(catalyst_app => 'AmuseWikiFarm',
                                               host => $site->canonical);
$root->get_ok('/login');
ok $root->submit_form(with_fields => { __auth_user => 'root', __auth_pass => 'root' });

foreach my $title (qw/one two tree/) {
    my $muse = path($site->repo_root, qw/t tt/, "to-test-$title.muse");
    $muse->parent->mkpath;
    $muse->spew_utf8(<<"MUSE");
#authors Author $title; Authors $title; Pinco, Pallino
#title Title $title
#topics First $title; Second #title
#lang en
#author My author
#source From "the" internet
#rights No <copycat>
#publisher <testing> publisher
#date 1923 and something else
#datefirst 1888 and something else
#subtitle This is a subtitle
#teaser This is the *teaser*
#notes These **are** the notes
#isbn 8790000000000
#sku bib12341234

Test $title
MUSE
}

$site->git->add('t');
$site->git->commit({ message => "Added files" });
diag "Updating DB from tree";
$site->update_db_from_tree;
while (my $j = $site->jobs->dequeue) {
    $j->dispatch_job;
    diag $j->logs;
}

my $annotation = $site->annotations->create({
                                             label => "Original",
                                             annotation_name => "original",
                                             annotation_type => "file",
                                            });

foreach my $title ($site->titles->all) {
    $title->add_to_title_annotations({
                                      annotation => $annotation,
                                      annotation_value => "/my/file.doc for " . $title->title,
                                     });
    ok $title->title_annotations->count;
    is $title->title_annotations->first->title->id, $title->id;
}
ok $site->annotations->count;
ok $annotation->title_annotations->count;
$annotation->delete;

my %annotation_types;

foreach my $type (qw/identifier text file/) {
    my $ann = $site->annotations->create({
                                          label => ucfirst($type),
                                          annotation_name => $type,
                                          annotation_type => $type,
                                          oai_pmh_field => $type eq 'file' ? 'full_uri' : 'description',
                                         });
    $annotation_types{$type} = $ann;
}

foreach my $title ($site->titles->all) {
    my %update;
    foreach my $ann ($site->annotations) {
        $update{$ann->annotation_id} = {
                                        value => $ann->label . " Test",
                                       };
        if ($ann->annotation_type eq 'file') {
            $update{$ann->annotation_id}{file} = 't/files/shot.pdf';
        }
    }
    my $res = $title->annotate(\%update);

    # check if the file was written
    ok -f "repo/" . $site->id . "/annotations/file/text/" .
      $title->f_archive_rel_path . "/" . $title->uri . '.pdf';

    ok $res->{success} or diag Dumper($res);

    is $title->title_annotations->count, 3;

    foreach my $up (values %update) {
        $up->{value} .= " x";
    }
    $res = $title->annotate(\%update);
    is $title->title_annotations->count, 3;

    $mech->get_ok(join('/', '/annotation/download',
                       $annotation_types{file}->annotation_id,
                       $title->f_class,
                       $title->uri,
                       'whatever'));

    # this is for librarians only
    $mech->get('/annotate/title/' . $title->id);
    is $mech->status, 401;

    $site->annotations->update({
                                private => 0,
                                active => 1,
                               });
    $mech->get_ok($title->full_uri);
    $mech->content_contains('Identifier Test x');
    $mech->content_contains('Text Test x');


    $root->get_ok($title->full_uri);
    $root->content_contains('Identifier Test x');
    $root->content_contains('Text Test x');

    $mech->get('/oai-pmh?verb=GetRecord&metadataPrefix=marc21&identifier=oai:0annotate0.amusewiki.org:' .
               $title->full_uri);
    my $oai_pmh_response = $mech->content;
    if ($oai_pmh_response =~ m{https://0annotate0.amusewiki.org(/annotation/download/.*?)</subfield>}) {
        my $annotation_file = $1;
        $mech->get_ok($annotation_file, "Checked $annotation_file");
    }
    else {
        die "No annotation download in $oai_pmh_response";
    }


    foreach my $aoi ($title->oai_pmh_records) {
        my (@relevant) = grep { $_->[0] =~ m/dc:(identifier|description)/ } @{$aoi->dublin_core_record};
        is scalar(@relevant), 7, "Found 7 records for DC " . $relevant[4][1] or die Dumper(\@relevant);
        is $relevant[5][1], "Identifier Test x";
        is $relevant[3][1], "Text: Text Test x";
    }
    $site->annotations->update({
                                private => 1,
                                active => 0,
                               });
    # inactive
    $mech->get_ok($title->full_uri);
    $mech->content_lacks('Identifier Test x');
    $mech->content_lacks('Text Test x');

    $root->get_ok($title->full_uri);
    $root->content_lacks('Identifier Test x');
    $root->content_lacks('Text Test x');


    foreach my $aoi ($title->oai_pmh_records) {
        my (@relevant) = grep { $_->[0] =~ m/dc:(identifier|description)/ } @{$aoi->dublin_core_record};
        is scalar(@relevant), 5, "Found 5 records for DC " . $relevant[3][1];
    }


    # inactive
    $site->annotations->update({
                                private => 0,
                                active => 0,
                               });
    $mech->get_ok($title->full_uri);
    $mech->content_lacks('Identifier Test x');
    $mech->content_lacks('Text Test x');

    $root->get_ok($title->full_uri);
    $root->content_lacks('Identifier Test x');
    $root->content_lacks('Text Test x');


    foreach my $aoi ($title->oai_pmh_records) {
        my (@relevant) = grep { $_->[0] =~ m/dc:(identifier|description)/ } @{$aoi->dublin_core_record};
        is scalar(@relevant), 5, "Found 5 records for DC " . $relevant[3][1];
    }

    # active but private, so logged in can see/edit
    $site->annotations->update({
                                private => 1,
                                active => 1,
                               });
    $mech->get_ok($title->full_uri);
    $mech->content_lacks('Identifier Test x');
    $mech->content_lacks('Text Test x');

    $root->get_ok($title->full_uri);
    $root->content_contains('Identifier Test x');
    $root->content_contains('Text Test x');


    foreach my $aoi ($title->oai_pmh_records) {
        my (@relevant) = grep { $_->[0] =~ m/dc:(identifier|description)/ } @{$aoi->dublin_core_record};
        is scalar(@relevant), 5, "Found 5 records for DC " . $relevant[3][1];
    }

    # if we have a bad value in the db: do not serve it.
    $title->title_annotations->update({ annotation_value => '../../../../../../../../../../../etc/passwd' });
    $mech->get(join('/', '/annotation/download',
                    $annotation_types{file}->annotation_id,
                    $title->f_class,
                    $title->uri,
                    'whatever'));
    is $mech->status, 404;
    ok $res->{success} or diag Dumper($res);

    foreach my $up (values %update) {
        $up->{remove} = 1;
    }
    $res = $title->annotate(\%update);
    ok $res->{success} or diag Dumper($res);

    $res = $title->annotate({
                             $annotation_types{file}->annotation_id => {
                                                                        value => 'dummy',
                                                                        file => 'dummy',
                                                                       },
                            });
    ok $res->{errors};
    diag Dumper($res);
}

ok path($site->repo_root, 'annotations', '.gitignore')->exists;

# reinsert anew
{
    my %update;
    foreach my $ann ($site->annotations) {
        $ann->update({ private => 0, active => 1 });
        $update{$ann->annotation_id} = {
                                        value => $ann->label . " New Test",
                                       };
        if ($ann->annotation_type eq 'file') {
            $update{$ann->annotation_id}{file} = 't/files/shot.pdf';
        }
    }
    foreach my $title ($site->titles) {
        $_->{value} .= " " . $title->uri for values %update;
        my $res = $title->annotate(\%update);
        ok $res->{success};
    }
    foreach my $ann ($site->annotations) {
        ok $ann->title_annotations->count;
        $ann->title_annotations->delete;
        is $ann->title_annotations->count, 0, "Annotation cleared";
    }
    $site->import_annotations_from_tree({ logger => sub { diag @_ } });
    foreach my $ann ($site->annotations) {
        ok $ann->title_annotations->count;
    }
}
# test slc and price with oai-pmh
{
    my $ap = $site->annotations->create({
                                         label => 'Price',
                                         annotation_name => 'price',
                                         annotation_type => 'text',
                                         oai_pmh_field => 'trade_price_value',
                                        });
    my $apc = $site->annotations->create({
                                         label => 'Currency',
                                         annotation_name => 'currency',
                                         annotation_type => 'text',
                                         oai_pmh_field => 'trade_price_currency',
                                        });
    my $as = $site->annotations->create({
                                         label => 'Shelf Location Code',
                                         annotation_name => 'slc',
                                         annotation_type => 'identifier',
                                         oai_pmh_field => 'slc',
                                        });
    my $title = $site->titles->first;
    diag $title->full_uri;
    $title->annotate({
                      $ap->annotation_id => { value => '30' },
                      $apc->annotation_id => { value => 'EUR' },
                      $as->annotation_id => { value => 'YY/X' },
                     });
    $mech->get('/oai-pmh?verb=GetRecord&metadataPrefix=marc21&identifier=oai:0annotate0.amusewiki.org:' .
               $title->full_uri . '.epub');
    my $xml = $mech->content;
    # author with indicator for first last or last first
    like $xml, qr{tag="100" ind1="0" ind2=" ">\s*<subfield code="a">Author one}s;
    like $xml, qr{tag="100" ind1="1" ind2=" ">\s*<subfield code="a">Pinco, Pallino}s;
    # isbn
    like $xml, qr{tag="020" ind1=" " ind2=" ">\s*<subfield code="a">8790000000000}s;
    # dates
    like $xml, qr{tag="363" ind1=" " ind2=" ">\s*<subfield code="i">1888}s;
    like $xml, qr{tag="363" ind1=" " ind2=" ">\s*<subfield code="i">1923}s;
    #price
    like $xml, qr{tag="365" ind1=" " ind2=" ">\s*<subfield code="b">30}s;
    like $xml, qr{tag="365" ind1=" " ind2=" ">\s*<subfield code="c">EUR}s;
    # slc
    like $xml, qr{tag="852" ind1=" " ind2=" ">\s*<subfield code="c">YY/X}s;
    # uri
    like $xml, qr{tag="856"\sind1="\s"\sind2="\s">\s*
                  <subfield\s+ code="u">https://0annotate0.amusewiki.org/library/[\w-]+\.epub</subfield>
                  \s*
                  <subfield\scode="q">application/epub\+zip</subfield>
                  \s*
                  <subfield\scode="y">EPUB
             }sx;
    # sku
    like $xml, qr{tag="024" ind1="8" ind2=" ">\s*<subfield code="a">bib123}s;
    like $xml, qr{These are the notes}, "HTML cleaned";
    like $xml, qr{This is the teaser}, "HTML cleaned";
    diag $xml;
    # the dates
    my ($datestamp) = $xml =~ m/<datestamp>(.+)<\/datestamp>/;
    sleep 1;
    my $uri = URI->new($site->canonical_url);
    my $now = DateTime->now(time_zone => 'UTC');
    $uri->path('/oai-pmh');
    $uri->query_form({ from => $now->iso8601 . 'Z', metadataPrefix => 'oai_dc', verb => 'ListRecords' });
    $mech->get_ok($uri);
    $mech->content_contains('noRecordsMatch');
    sleep 1;
    $title->annotate({
                      $ap->annotation_id => { value => '300 EUR' },
                      $as->annotation_id => { value => 'YYx/Xx' },
                     });
    $mech->get_ok($uri);
    $mech->content_lacks('noRecordsMatch');
    $mech->content_contains('YYx/Xx');

    $now = DateTime->now(time_zone => 'UTC');
    sleep 1;
    $title->annotate({
                      $ap->annotation_id => { value => '' },
                      $as->annotation_id => { value => '' },
                     });
    $mech->get_ok($uri);
    $mech->content_lacks('noRecordsMatch');
    $mech->content_lacks('tag="852"') or diag $mech->content;
    $mech->content_lacks('tag="365"') or diag $mech->content;
    # test the upload

    my $af = $site->annotations->create({
                                         label => 'Raw Scan',
                                         annotation_name => 'rawscan',
                                         annotation_type => 'file'
                                        });
    $root->get_ok('/action/text/new');
    my $body = $root->content;
    foreach my $str ($ap->html_form_name,
                     $as->html_form_name,
                     $af->html_form_name,
                     $af->label,
                     $ap->label,
                     $as->label) {
        like $body, qr{\Q$str\E}, "Found $str in the body";
    }
    ok $root->form_id('ckform'), "Found the form for uploading stuff";
    $root->set_fields(
                      uri => "my-final-test-with-annotation",
                      title => "Final test with annotation",
                      $ap->html_form_name => "300 EUR",
                      $as->html_form_name => "ZZZxxx/XXXxxx",
                      $af->html_form_name => [ 't/files/shot.pdf', 'shot.pdf' ],
                     );
    $root->tick(no_muse_body => 1);
    $root->click('go');
    while (my $j = $site->jobs->dequeue) {
        $j->dispatch_job;
        diag $j->logs;
    }
    my $annotated = $site->titles->find({ uri => "my-final-test-with-annotation" });
    ok $annotated;
    is $annotated->title_annotations->count, 3;
    foreach my $ta ($annotated->title_annotations->all) {
        ok $ta->annotation_value, "Found " . $ta->annotation_value;
    }
    my $got = $site->generate_spreadsheet_catalog;
    ok $got;
    diag $got->slurp_utf8;

    my $rev = $site->create_new_text({
                                      no_muse_body => 1,
                                      $ap->html_form_name => "666 EUR",
                                      $as->html_form_name => "Test-SLC",
                                      # this should be skipped
                                      $af->html_form_name => 't/files/shot.pdf',
                                      title => "Annotation Test",
                                      author => "Pinco Pallino",
                                     }, 'text');
    $rev->commit_version;
    $rev->publish_text(sub { diag $@ });
    $mech->get_ok('/library/pinco-pallino-annotation-test?bare=1');
    $mech->content_contains("Test-SLC");
    $mech->content_contains("666 EUR");
}

{
    $site->edit_annotations_from_params({ create_annotation => 'annotx' });
    my $annotation = $site->annotations->find({ annotation_name => 'annotx' });
    ok $annotation;
    my $id = $annotation->annotation_id;
    my %params = (
                  create_annotation => 'annotxxxx',
                  "edit-annotation-$id" => 1,
                  "annotation-annotation_type-$id" => 'identifier',
                  "annotation-label-$id" => "Label",
                  "annotation-active-$id" => 1,
                  "annotation-private-$id" => 0,
                  "annotation-priority-$id" => 9,
                  "annotation-oai_pmh_field-$id" => "test",
                 );
    $root->get_ok('/settings/categories');
    foreach my $k (sort keys %params) {
        $root->content_contains(qq{name="$k"});
    }
    $site->edit_annotations_from_params(\%params);
    $annotation->discard_changes;
    is $annotation->active, 1;
    is $annotation->private, 0;
    is $annotation->priority, 9;
    is $annotation->label, "Label";
    is $annotation->oai_pmh_field, "test";
    is $annotation->annotation_type, "identifier";
    ok $site->annotations->find({ annotation_name => 'annotxxxx' }), "New annotation created";

}

{
    $root->get_ok('/action/text/new');
    my $content = $root->content;
    my %submit;
    foreach my $i (@{ $site->spreadsheet_catalog_specification({ include_files => 1 })}) {
        if ($i->{name} eq 'deleted' or $i->{name} eq 'pubdate') {
            next;
        }
        like $content, qr{\Qname="$i->{name}"\E}, "Found $i->{name} in the page";
        $submit{$i->{name}} = $i->{name};
        if ($i->{name} =~ m/-annotation-file-/) {
            $submit{$i->{name}} = 't/files/shot.pdf';
        }
    }
    diag $content;
    ok $root->submit_form(with_fields => \%submit,
                          button => 'go',
                         ), "Submitted the form";
    if ($root->uri->path =~ m/edit\/uri\/(\d+)/) {
        my $revision = $site->revisions->find($1);
        ok $revision;
        my $muse_body = $revision->muse_body;
        my $title = $revision->title;
        foreach my $i (@{ $site->spreadsheet_catalog_specification({ include_files => 1 })}) {
            my $h = $i->{name};
            my $m = $i->{method};
            if ($h eq 'uri' or $h eq 'deleted' or $h eq 'pubdate') {
                next;
            }
            if ($m and $m eq 'get_annotation_value') {
                my $val = $title->$m(@{$i->{args}});
                if ($h =~ m/-annotation-file-/) {
                    my $path = path($site->repo_root, $val);
                    ok $root->get_ok($val, "$val accessible from the web");
                }
                else {
                    is $val, $h, "Found the $h annotation";
                }
            }
            else {
                like $muse_body, qr{\Q#$h $h\E};
            }
        }
    }
}
{
    my $indexes = $site->static_indexes_generator;
    my $titles = $indexes->create_titles;
    diag Dumper($titles);
    diag Dumper($site->titles->static_index_tokens);
}
