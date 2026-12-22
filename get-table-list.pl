#!/usr/bin/env perl
# NAME
#     get-table-list.pl - List current and historic Zabbix database tables
#
# SYNOPSIS
#     This is mainly a helper script for developing the backup script.
#
#     It queries the tags of the Zabbix Git repository (using "git" and "curl"),
#     fetches the schema definitions of tagged Zabbix versions and prints out a
#     list of all tables together with the first and last Zabbix version where
#     they were used.
#
#     By default only the stable tags created after the newest version known in
#     the __DATA__ section of ./zabbix-dump are read (incremental mode): their
#     tables are merged into the known list. The tags are listed in
#     chronological order (date of the tagged commit) through the Bitbucket
#     REST API of git.zabbix.com, so maintenance releases of older branches
#     published after the newest known version are read too.
#     If the newest known version cannot be found in that list, all tags are
#     read, as with --full.
#
#     get-table-list.pl [--update] [--full]
#
#     --update  Also rewrite the __DATA__ section of ./zabbix-dump with the new
#               list. The SCHEMAONLY flag of known tables is kept; new tables
#               are added WITHOUT it (full backup) and reported on STDOUT as
#               "NEW_TABLE <name>" lines, so they can be classified by hand.
#     --full    Read all tagged Zabbix versions beginning from 1.3.1 instead of
#               only the new ones (this takes a while). Version ranges are
#               rebuilt from scratch; tables only known to zabbix-dump are kept.
#
# HISTORY
#     v0.1 - 2014-09-19 First version
#
# AUTHOR
#     Jens Berthold (maxhq), 2020
use strict;
use warnings;

use version;
use Getopt::Long;
use JSON::PP;

my $UPDATE = 0;
my $FULL = 0;
GetOptions('update' => \$UPDATE, 'full' => \$FULL) or die "Usage: $0 [--update] [--full]\n";

my $REPO = 'https://git.zabbix.com/scm/zbx/zabbix.git';
my $REPO_WEB = 'https://git.zabbix.com/projects/ZBX/repos/zabbix/raw';
my $REPO_API = 'https://git.zabbix.com/rest/api/1.0/projects/ZBX/repos/zabbix';

# stable release tags only: skip release candidates, betas and tags like "zabicom-xxx"
my $STABLE_TAG = qr{^ \d+ \. \d+ ( \. \d+ )? $}x;

sub stop {
	my ($msg) = @_;
	print STDERR "ERROR: $msg\n";
	exit 1;
}

# sort version numbers correctly
sub cmpver {
	my ($a, $b) = @_;

	# split version parts: 1.2.3rc1 --> 1  2  3rc1
	my @a_parts = split /\./, $a;
	my @b_parts = split /\./, $b;

	for (my $i=0; $i<scalar(@a_parts); $i++) {
		return 1 if $i >= scalar(@b_parts);
		# split number parts: 3rc1 --> 3  rc  1
		my ($a_num, $a_type, $a_idx) = $a_parts[$i] =~ m/^(\d+)(\D+)?(\d+)?$/;
		my ($b_num, $b_type, $b_idx) = $b_parts[$i] =~ m/^(\d+)(\D+)?(\d+)?$/;
		my $cmp;
		# 3 before 4
		$cmp = $a_num <=> $b_num;   return $cmp unless $cmp == 0;
		# 3rc1 before 3
		return -1 if     $a_type and not $b_type;
		return  1 if not $a_type and     $b_type;
		# a1 before b1
		$cmp = ($a_type//"") cmp ($b_type//""); return $cmp unless $cmp == 0;
		# rc1 before rc2
		$cmp = ($a_idx//0) <=> ($b_idx//0);   return $cmp unless $cmp == 0;
	}
	# 1.2 before 1.2.1
	return -1 if scalar(@a_parts) < scalar(@b_parts);
	# equal
	return 0;
}

# Get tag list from repo:
sub get_taglist {
	print "Querying existing tags from $REPO...\n";

	# Returned format:
	#	7f6b20903537b9bbf72fe2b75ab7fac557856aad	refs/tags/1.0
	#	693709cc4a80777f7759856c853b38cbc920f068	refs/tags/1.1
	my @tags_raw = `git ls-remote -t $REPO`;
	# remove trailing newline
	chomp @tags_raw;
	# skip release candidates, betas and tags like "zabicom-xxx"
	@tags_raw = grep { m{ refs/tags/ (.*) $}x and $1 =~ $STABLE_TAG } @tags_raw;

	# Create HashRef:
	#   1.0 => 7f6b20903537b9bbf72fe2b75ab7fac557856aad
	#   1.1 => 693709cc4a80777f7759856c853b38cbc920f068
	return {
		map { m{^ (\w+) \s+ refs/tags/ (.*) $}x; $2 => $1 } @tags_raw
	};
}

# Get the stable tags created after $known (newest first), in the order of the
# Bitbucket REST API (orderBy=MODIFICATION: date of the tagged commit).
# Returns undef if $known is not found or the API cannot be read.
sub get_tags_since {
	my ($known) = @_;
	print "Querying tags created after $known from $REPO_API...\n";

	my @new;
	my $start = 0;
	for my $page (1..50) {
		my $raw = `curl -sf '$REPO_API/tags?orderBy=MODIFICATION&limit=100&start=$start'`;
		if ($? != 0 or !$raw) {
			print "Could not read the tag list from the REST API\n";
			return undef;
		}
		my $res = eval { decode_json($raw) };
		if (!$res or ref $res->{values} ne 'ARRAY') {
			print "Unexpected answer from the REST API\n";
			return undef;
		}
		for my $t (@{$res->{values}}) {
			my $tag = $t->{displayId} // '';
			next unless $tag =~ $STABLE_TAG;
			return \@new if $tag eq $known;
			push @new, $tag;
		}
		last if $res->{isLastPage} or !defined $res->{nextPageStart};
		$start = $res->{nextPageStart};
	}
	print "Tag $known not found in the REST API tag list\n";
	return undef;
}

# Read old table informations from zabbix-dump
sub get_old_tabinfo {
	my $tabinfo_old = {};

	open my $fh, '<', './zabbix-dump' or stop("Couldn't find 'zabbix-dump': $!");

	my $within_data_section = 0;
	while (<$fh>) {
	    chomp;
	    if (/^__DATA__/) { $within_data_section = 1; next }
	    next unless $within_data_section;
	    my ($table, $from, undef, $to, $mode) = split /\s+/;

	    $tabinfo_old->{$table} = {
		    from => $from,
	        to => $to,
	        schema_only => ($mode//"") eq "SCHEMAONLY" ? 1 : 0,
		};
	}

	return $tabinfo_old;
}



`which git` or stop("No Git client found");

my $tabinfo_old = get_old_tabinfo(); # old data from zabbix_dump

my $tags = get_taglist();
my ($newest_tag) = sort { cmpver($b,$a) } keys %$tags;
stop("No stable tags found in $REPO") unless $newest_tag;

# newest Zabbix version known to zabbix-dump
my ($known) = sort { cmpver($b,$a) } map { $_->{to} } values %$tabinfo_old;

my @scan; # tags to read
if (!$FULL) {
	my $new = $known ? get_tags_since($known) : undef;
	if ($new) {
		@scan = @$new;
		print "Incremental mode: newest known version $known, new tags: "
			. (@scan ? join(' ', sort { cmpver($a,$b) } @scan) : 'none') . "\n";
	} else {
		print "Falling back to a full scan\n";
		$FULL = 1;
	}
}
@scan = keys %$tags if $FULL;

my $tabinfo = {}; # for each table, create a list of Zabbix versions that know it
my %tables_in; # tag => number of tables found

my %schema_missing; # tags without schema (e.g. network errors)

print "Reading table schemas...\n";

# Loop over tags and read table schema
for my $tag (sort { cmpver($a,$b) } @scan) {
	next if cmpver($tag, "1.3.1") < 0; # before Zabbix 1.3.1, schema was stored as pure SQL

	my ($schema, $subdir);

	printf " - %-8s %s", $tag, "Looking for schema...";
	# search in subdir /schema (<= 1.9.8) and /src for schema.(sql|tmpl)
	for my $sub (qw(schema src)) {
		# file list:
		#	100644 blob 1f0a05eb826dfcdb26f9429ad30c720454374ca1	data.tmpl
		#	100644 blob b98b5eecc62731508c09d9e76d7aed9d4eb201f2	schema.tmpl
		my @files_raw = `curl -sf $REPO_WEB/create/$sub?at=refs%2Ftags%2F$tag`;
		next unless @files_raw; # directory not found?
		chomp @files_raw; # remove trailing newline
		my @files = map { /^ \d+ \s+ \w+ \s+ \w+ \s+ (.*) $/x; $1 } @files_raw;

		($schema) = grep /^schema\.(sql|tmpl)/, @files;
		$subdir = $sub;
		last;
	}
	if (!$schema) {
		print "\nNo schema found in tag $tag\n";
		$schema_missing{$tag} = 1;
		next;
	}
	print " Processing ($schema)... ";
	my @table = `curl -sf $REPO_WEB/create/$subdir/$schema?at=refs%2Ftags%2F$tag`;
	for (@table) {
		chomp;
		next unless m/^TABLE/;
		my (undef, $table) = split /\|/;
		$tabinfo->{$table} //= [];
		push @{$tabinfo->{$table}}, $tag;
		$tables_in{$tag}++;
	}
	print " Done\n";
}

#
# Merge with the list of zabbix-dump
#
my %lines; # table => [ first use, last use, schema only ]
my @new_tables;
# keep tables that are only known to zabbix-dump (dropped tables in incremental
# mode; should not happen in full mode)
for my $tab (keys %$tabinfo_old) {
	my $o = $tabinfo_old->{$tab};
	$lines{$tab} = [ $o->{from}, $o->{to}, $o->{schema_only} ];
}
for my $tab (keys %$tabinfo) {
	my $old = $tabinfo_old->{$tab};
	my ($from, $to) = ($tabinfo->{$tab}->[0], $tabinfo->{$tab}->[-1]);
	if ($old and !$FULL) {
		$from = $old->{from} if cmpver($old->{from}, $from) < 0;
		$to   = $old->{to}   if cmpver($old->{to},   $to)   > 0;
	}
	push @new_tables, $tab unless $old;
	$lines{$tab} = [ $from, $to, $old ? $old->{schema_only} : 0 ];
}

#
# Print out results
#
print "\n\n";
print "TABLE                      FIRST USE  LAST USE  MODE\n";
print "----------------------------------------------------\n";
my %is_new = map { $_ => 1 } @new_tables;
for my $tab (sort keys %lines) {
	my ($from, $to, $schema_only) = @{$lines{$tab}};
	my $mode = $is_new{$tab} ? '  <-- NEW TABLE! Only store schema?'
		: $schema_only ? '  SCHEMAONLY' : '';
	printf "%-26s %-8s - %-8s%s\n", $tab, $from, $to, $mode;
}

exit 0 unless $UPDATE;

#
# Update __DATA__ section of zabbix-dump
#
my @missing = sort { cmpver($a,$b) } keys %schema_missing;
stop("Could not read the schema of tag(s) @missing, not updating zabbix-dump")
	if @missing and !$FULL;
stop("Could not read the schema of the newest tag $newest_tag, not updating zabbix-dump")
	if $schema_missing{$newest_tag};
# new tags are recent releases: each must have a plausible schema
for my $tag ($FULL ? () : @scan) {
	stop("Suspiciously few tables found in tag $tag ($tables_in{$tag}), not updating zabbix-dump")
		if ($tables_in{$tag} // 0) < 100;
}
stop("Suspiciously few tables found (" . scalar(keys %lines) . "), not updating zabbix-dump")
	if scalar(keys %lines) < 100;

open my $in, '<', './zabbix-dump' or stop("Couldn't read 'zabbix-dump': $!");
my $head = '';
while (<$in>) { $head .= $_; last if /^__DATA__$/ }
close $in;

my $data = '';
for my $tab (sort keys %lines) {
	my ($from, $to, $schema_only) = @{$lines{$tab}};
	my $line = sprintf("%-26s %-8s - %-8s%s", $tab, $from, $to, $schema_only ? '  SCHEMAONLY' : '');
	$line =~ s/\s+$//;
	$data .= "$line\n";
}

open my $out, '>', './zabbix-dump.tmp' or stop("Couldn't write 'zabbix-dump.tmp': $!");
print $out $head, $data;
close $out or stop("Couldn't write 'zabbix-dump.tmp': $!");
chmod((stat './zabbix-dump')[2] & 07777, './zabbix-dump.tmp');
rename './zabbix-dump.tmp', './zabbix-dump' or stop("Couldn't replace 'zabbix-dump': $!");

print "\nUpdated __DATA__ section of zabbix-dump (newest tag: $newest_tag, "
	. ($FULL ? "full scan" : "incremental since $known") . ")\n";
print "NEW_TABLE $_\n" for sort @new_tables;
