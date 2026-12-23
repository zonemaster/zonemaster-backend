use 5.14.2;
use strict;
use warnings;
use Time::HiRes qw ( time );
use Digest::MD5 qw( md5_hex );

use Readonly;
use Zonemaster::Backend::Config;

Readonly my $TARGET_SCHEMA_VERSION   => 2;
Readonly my $EXPECTED_SCHEMA_VERSION => $TARGET_SCHEMA_VERSION - 1;

my $config = Zonemaster::Backend::Config->load_config();
say "Configured database engine: ", $config->DB_engine;

my $db               = $config->new_DB();
my $detected_version = $db->get_schema_version();
say "Target database schema version: ",        $TARGET_SCHEMA_VERSION;
say "Expected pre-migration schema version: ", $EXPECTED_SCHEMA_VERSION;
say "Detected database schema version: ",      $detected_version;

if ( $detected_version eq $TARGET_SCHEMA_VERSION ) {
    say "Schema already at target version.";
    exit 0;
}
elsif ( $detected_version ne $EXPECTED_SCHEMA_VERSION ) {
    say "Schema version requirement not met!";
    exit 2;
}

print "Starting database migration for changes introduced by two pull requests:\n" .
    "* Updates the authorization model and adds support for small batches\n" .
    "  (https://github.com/zonemaster/zonemaster-backend/pull/1263)\n" .
    "* Formal states (https://github.com/zonemaster/zonemaster-backend/pull/1270)\n\n";

my $dbh    = $db->dbh;
my $engine = $config->DB_engine;
my %batches;

my $success = eval {
    $dbh->begin_work;

    if ( $engine eq 'MySQL' ) {
        # For pull request #1270
        $dbh->do(
            'ALTER TABLE test_results ADD COLUMN state VARCHAR(20) NOT NULL DEFAULT \'waiting\''
            );
        $dbh->do(
            'ALTER TABLE test_results ADD CONSTRAINT test_results_state_check CHECK (state IN (\'waiting\', \'running\', \'completed\', \'cancelled\', \'crashed\'))'
            );
        # For pull request #1263
        $dbh->do(
            q{
                ALTER TABLE batch_jobs
                ADD COLUMN hash_batch_id VARCHAR(18)
                    CHARACTER SET ascii COLLATE ascii_bin
                AFTER id,
                ADD UNIQUE (hash_batch_id)
            }
        );
    }
    elsif ( $engine eq 'PostgreSQL' ) {
        # For pull request #1270
        $dbh->do(
            'ALTER TABLE test_results ADD COLUMN state VARCHAR(20) NOT NULL DEFAULT \'waiting\''
            );
        $dbh->do(
            'ALTER TABLE test_results ADD CONSTRAINT test_results_state_check CHECK (state IN (\'waiting\', \'running\', \'completed\', \'cancelled\', \'crashed\'))'
            );

        # For pull request #1263
        $dbh->do(
            q{
                ALTER TABLE batch_jobs
                ADD COLUMN hash_batch_id VARCHAR(18)
                    CHECK (hash_batch_id COLLATE "C" ~ '^B-[a-f0-9]{16}$')
            }
        );
        $dbh->do(
            'ALTER TABLE batch_jobs ADD UNIQUE (hash_batch_id)'
        );

    }
    elsif ( $engine eq 'SQLite' ) {

        # SQLite supports adding a column with a CHECK constraint via ALTER TABLE.
        # (On SQLite < 3.37 the CHECK is not validated against pre-existing rows,
        # which is harmless here: the DEFAULT fills them with 'waiting' (#1270)
        # or additional step fills them with a Hash Batch ID (#1263).)

        # For pull request #1270
        $dbh->do(
            'ALTER TABLE test_results ADD COLUMN state VARCHAR(20) NOT NULL DEFAULT \'waiting\' CHECK (state IN (\'waiting\', \'running\', \'completed\', \'cancelled\', \'crashed\'))'
            );
        # For pull request #1263
        $dbh->do(
            q{
                ALTER TABLE batch_jobs
                ADD COLUMN hash_batch_id VARCHAR(18)
                    CHECK (
                        length(hash_batch_id) = 18
                        AND hash_batch_id GLOB 'B-*'
                        AND substr(hash_batch_id, 3) NOT GLOB '*[^a-f0-9]*'
                    )
            }
        );
        $dbh->do(
            'CREATE UNIQUE INDEX batch_jobs__hash_batch_id ON batch_jobs (hash_batch_id)'
        );
    }
    else {
        die "Unsupported database engine: $engine";
    }
    # For pull request #1270

    # Back-fill state for existing rows based on progress.
    $dbh->do( "UPDATE test_results SET state = 'completed' WHERE progress = 100" );
    $dbh->do( "UPDATE test_results SET state = 'running' WHERE progress > 0 AND progress < 100" );

    # Create INDEX
    $dbh->do( "CREATE INDEX test_results__batch_id_state ON test_results (batch_id, state)" );
    $dbh->do( "CREATE INDEX test_results__state ON test_results (state)" );

    # For pull request #1263

    # Create Hash Batch ID for every entry in the batch_jobs table
    my $ids = $dbh->selectcol_arrayref(
        'SELECT id FROM batch_jobs'
    );

    foreach my $id (@{$ids}) {
        my $now           = time();
        my $hash_batch_id = 'B-' . substr(md5_hex($now.rand()), 0, 16);

        $dbh->do(
            'UPDATE batch_jobs SET hash_batch_id = ? WHERE id = ?',
            undef, $hash_batch_id, $id
        );
        $batches{$id} = $hash_batch_id;
    }

    # Make hash_batch_id NOT NULL and enforce its format after populating all rows
    if ( $engine eq 'MySQL' ) {
        $dbh->do(
            q{
                ALTER TABLE batch_jobs
                MODIFY COLUMN hash_batch_id VARCHAR(18)
                    CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
                ADD CONSTRAINT batch_jobs_hash_batch_id_check
                    CHECK (hash_batch_id REGEXP '^B-[a-f0-9]{16}$')
            }
        );
    }
    elsif ( $engine eq 'PostgreSQL' ) {
        $dbh->do(
            q{
                ALTER TABLE batch_jobs
                ALTER COLUMN hash_batch_id SET NOT NULL
            }
        );
    }
    elsif ( $engine eq 'SQLite' ) {
        $dbh->do(
            q{
                CREATE TABLE batch_jobs_new (
                    id integer PRIMARY KEY,
                    hash_batch_id VARCHAR(18) NOT NULL
                        CHECK (
                            length(hash_batch_id) = 18
                            AND hash_batch_id GLOB 'B-*'
                            AND substr(hash_batch_id, 3) NOT GLOB '*[^a-f0-9]*'
                        ),
                    username character varying(50) NOT NULL,
                    created_at DATETIME NOT NULL,

                    UNIQUE (hash_batch_id)
                )
            }
        );
        $dbh->do(
            q{
                INSERT INTO batch_jobs_new
                    (id, hash_batch_id, username, created_at)
                SELECT id, hash_batch_id, username, created_at
                FROM batch_jobs
            }
        );
        $dbh->do(
            'DROP TABLE batch_jobs'
        );
        $dbh->do(
            'ALTER TABLE batch_jobs_new RENAME TO batch_jobs'
        );
    }


    # For both pull requests

    # Update schema version.
    $dbh->do(
        'UPDATE schema_version SET version = ? WHERE version = ?',
        {},
        $TARGET_SCHEMA_VERSION,
        $EXPECTED_SCHEMA_VERSION
        );

    $dbh->commit;
    1;
};

if ( !$success ) {
    my $error = $@;
    eval { $dbh->rollback };
    my $msg = "Migration failed: $error\n";
    if ( $engine eq 'MySQL' ) {
        $msg .= <<"EOT";
Note: Neither MySQL nor MariaDB support transactional DDL, so the database may be
left partially migrated (the changes above were not rolled back). Before re-running
this script, manually undo any changes that were already applied, i.e.:

For MySQL:
ALTER TABLE test_results DROP CHECK test_results_state_check;
ALTER TABLE batch_jobs DROP CHECK batch_jobs_hash_batch_id_check;

For MariaDB:
ALTER TABLE test_results DROP CONSTRAINT test_results_state_check;
ALTER TABLE batch_jobs DROP CONSTRAINT batch_jobs_hash_batch_id_check;

For both MySQL and MariaDB:
DROP INDEX test_results__batch_id_state ON test_results;
DROP INDEX test_results__state ON test_results;
ALTER TABLE test_results DROP COLUMN state;
ALTER TABLE batch_jobs DROP COLUMN hash_batch_id;

EOT
    }
    die $msg;
}
else {
    if (%batches) {
        say "Use Hash Batch ID for stored batches instead of deprecated integer Batch ID:\n";
        for my $id (sort keys %batches) {
            say "$id => $batches{$id}";
        }
        say;
    }
    say "Migration done";
}
