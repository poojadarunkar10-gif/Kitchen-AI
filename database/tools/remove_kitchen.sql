-- =============================================================================
-- Kitchen AI - delete ALL data of one kitchen (closed account, or test data).
--   sql -name "<connection>" @tools/remove_kitchen.sql <kitchen_id> <slug> <DRYRUN|DELETE>
-- DRYRUN (default) shows what would be deleted and rolls back. DELETE commits.
-- Before deleting a real kitchen: export its orders and payments if tax law still
-- requires you to keep them (see docs/GO-LIVE.md).
-- =============================================================================
set serveroutput on feedback off verify off
alter session disable parallel dml;
begin
    ka_ops.purge_kitchen(to_number('&1'), '&2');
    if upper('&3') = 'DELETE' then
        commit;
        dbms_output.put_line('Deleted and committed.');
    else
        rollback;
        dbms_output.put_line('Dry run: nothing deleted. Pass DELETE as the third argument to delete.');
    end if;
exception
    when others then
        rollback;
        raise;
end;
/
exit
