CREATE OR REPLACE PROCEDURE haf_admin_test_when()
LANGUAGE 'plpgsql'
    AS
$BODY$
DECLARE
  _row TEXT;
BEGIN
FOR _row in
  SELECT (ROW(f.table_name, f.table_schema_hash, f.columns_hash, f.constraints_hash, f.indexes_hash)::text) FROM hive_update.calculate_schema_hash() AS f
  EXCEPT SELECT unnest(ARRAY[
    '(blocks,6943f52d-ec57-ed27-b2e3-d8ba4b3288ca,4397b404-c56c-84e1-952e-a73d29745394,4c7b832d-5d52-83fe-fd2b-7e7a69416fae,2b354f61-618a-da7d-3380-3e12c45a3f30)',
    '(hive_state,1a8addc3-be2d-fb14-206b-a766ef7036a9,37cdfd63-5fcd-02fb-6131-90dd3c09cdcf,77ed7932-7dab-20e3-b506-4a2d3fccfe75,db0a6fb3-b072-2629-7a5d-0fa6487b43f5)',
    '(transactions,84acf1af-2135-ce64-81d2-525f39023daf,0f27697c-9491-1a83-8e17-ef4bba34b5ea,d1456ff1-2474-ca5b-3b82-be0086c298f0,7766bb78-548b-dc33-4ebe-e5523196b1fb)',
    '(transactions_multisig,a1cc4195-2d73-eb00-3012-8fbf46dac280,2fae1b96-5a99-7b17-5163-ae45a2b02518,70f65c01-a33c-608b-b0e8-bd29f92615c9,cc576d3f-5919-0a1f-f851-1c008877b33a)',
    '(operation_types,dd6c8768-2bc2-2b76-3246-292b108f744f,cf35886f-de4e-e064-b170-fd4186ea9148,0dc429a2-22b0-2d05-44d6-cc66d48082b6,08d2ba03-e127-e0ad-aaee-657b3aa27bae)',
    '(custom_json_types,6bd7060c-a1f3-21fd-013d-cdba0fd46c8e,f5fe705b-9760-b531-d8a0-3d795733a6df,c66fbf43-cb33-301a-20b3-685c2f3e4c4c,5ec0224a-2b65-f83a-6d9d-61363595386f)',
    '(operations,9195522a-5c00-87cf-49ee-5b18aecd5d00,958ebe39-cf52-cc92-8f3b-14345ac76ce1,3f9db4b1-53fd-5fb9-947d-36bdc19afa06,da028dce-aa3d-851f-711d-254f275d449f)',
    '(applied_hardforks,a5f46bc5-1411-9275-ab7c-4ac4f9067e80,cc12f996-6a6b-d8d1-3c37-567f4affedfb,e9c77910-32e5-8f5a-87f3-cc1d5361c067,b574c705-0de0-5e63-a62e-c98c7917893e)',
    '(accounts,9c43f538-b5c3-9006-0c76-2a438a32c626,d823f943-fb86-a5be-a277-4029f2ebfd60,d1104ad7-86e7-2870-fcf6-b06c104eba09,13ab4e33-e66a-2b30-cf72-e7ef17888f55)',
    '(account_operations,1a8b0b1c-02e5-cba2-d5fd-644f17d4bcf0,05a35977-6d65-dc9a-6df1-d51f6ed47640,d4594e73-b464-d65d-e33b-72691c414226,902b89e1-b594-309e-7df3-740f0d89b74c)',
    '(account_operations_clustered_partitions,3e3e3697-dd2c-4cfc-3c11-ea3a5d7364fd,280e5805-2b5a-cf42-9029-17b45ea405ee,f01b816e-d56b-7915-b919-3429460858dd,fd2bd01f-dc01-b395-2efe-a0f311388101)',
    '(fork,a86a9a09-df69-083b-d60d-e08267dd4055,7a370e3d-dce9-c286-ed72-fc52c5ba6dcd,197844f1-1317-5bc9-731b-6a445868da98,8bc60323-f3d8-b277-4470-7d395f37fef8)',
    '(blocks_reversible,26b08c7f-c597-d8be-82b1-873fa7ef9008,55ac60c5-6fff-bd39-3688-75db00707ee0,ea55e361-2849-0d21-bbd5-66cc76667eec,38cd3744-a4c4-24a5-545a-3b8fb11330ba)',
    '(transactions_reversible,66406ab1-cacd-574e-8bff-518d76404a9a,65a1df51-4813-52e8-5750-bdf134726882,1158aa24-91c1-dbc9-3f5b-98b1d83717dc,0b19bfdb-f0e2-8936-aa5c-56a41e213bf3)',
    '(transactions_multisig_reversible,7c089df2-c756-8ea2-41dd-004d2452986c,f59fe248-f829-91a0-fcf8-212ba1c34136,784b72cf-98ee-0e78-8dfd-b8d4746fa297,5e64750e-75a8-686e-1153-706d9850b68a)',
    '(operations_reversible,68f9a620-6e2c-85b4-6054-8959ce5eda76,6ae9eae5-3619-5583-654d-1ff529082b3c,47f2295e-a9a6-e487-9609-b4f83da76050,fe9a47f8-5832-a012-7398-73d4dd278302)',
    '(accounts_reversible,4bf88047-1295-43ae-59f6-86124fa7b53f,d092cacd-a1ca-369a-0307-82b31779bb5b,c80ea5a5-3499-c1de-8ae0-a0ba05c4f6e3,d5fdf00a-dcf2-2447-bf72-2fb090af3ed0)',
    '(account_operations_reversible,2ef45bd9-e4de-f9e5-7502-34ddb5d188e1,655e989d-547d-cefa-f463-62feb02bea9b,41c0c887-e689-bae9-c7f9-0b3b445708af,8a3746dd-fa5b-644f-399d-348b864df570)',
    '(applied_hardforks_reversible,f5129d5e-5b98-7f93-b786-d55899b5b8b5,d6cca068-2076-4e87-5c24-85618ff564ac,fee57151-3162-0c46-424a-da912e742160,3eeef00d-0e16-421e-659e-7ee2b12aa7eb)',
    '(contexts_attachment,c99e00c4-bc99-eb5d-1071-310575d2655a,0007a55e-0b74-b8b1-fb0d-a2e2b82a05bd,3e2b74cd-8a9a-2768-c01b-c8a307e8267d,90df8e77-2984-5c96-2a9f-908b8e7604dc)',
    '(contexts,24389d70-caf3-58a5-fd1f-3d0fa08199eb,d1d48929-a340-f1f0-3a5d-39ac5a86276e,4a82cf7a-fd28-61ec-f852-e591c0690ad0,8672562f-b341-b429-c70d-0d9a00dd18d7)',
    '(operation_stage_chunks,d89368c9-4b97-20b5-f941-b35c1060507d,03c6f52e-1247-654d-0477-eb9bddfd6293,68a5f8da-3f1a-f06e-22dc-d32e4f3d0a73,358c0477-532f-9f09-3075-d6d9450bfc67)',
    '(operation_stage_attaches,23310ac2-848e-0396-f913-9f4e8e4c5aab,efedd314-6cee-6e0a-888d-b55ff22de816,ba2b45bd-c11e-2a4a-6e86-aab2ac693cbb,ba2b45bd-c11e-2a4a-6e86-aab2ac693cbb)',
    '(contexts_log,80122d29-15e5-b9a7-30e2-1cf4987bd9c9,aa673368-dc31-cf26-d7ec-fa46acd87a32,10c38e8d-5c8f-f588-0f62-9dab0e663ba6,e3d046e4-144c-4cda-176c-0f7f1a690d08)',
    '(applications,27a58577-32d5-79c2-a35c-80c773d6e471,57c787ac-f015-d90f-6431-3066da8d368d,f5e40caa-8e01-21d8-5b1e-749548dee232,d1b9db3a-ff61-0e90-d6e8-8910a55095c5)',
    '(application_dependencies,d8bad81b-a68b-5bb3-9bbc-d3e138e870e4,ce8a9c71-50d5-6532-2917-331d06c3d631,b857c711-c96b-acde-c036-9fc824c9183f,7ee77aee-b40e-7d0c-f067-6e5d9a5af6f4)',
    '(vacuum_requests,93bb717f-f722-4a9b-e1ed-fa1f0ee04760,8353437c-b27f-1159-8643-a9bd74700b79,402279c7-c8d7-607f-60e3-76d8d3457595,7ded1a6c-68ea-60ac-e3d5-4b360db54dce)',
    '(table_schema,1b414fdc-af7d-4859-1a10-9ab25fe967fd,858a9152-2f70-a7d2-fe74-26b3107e8082,ba2b45bd-c11e-2a4a-6e86-aab2ac693cbb,ba2b45bd-c11e-2a4a-6e86-aab2ac693cbb)',
    '(write_ahead_log_state,3c18769a-7950-ff27-266a-9be458ad73d0,965e0911-8d91-bef3-8a23-c92726e98508,5b8e1f09-4d13-91f1-53fa-dcdb4986e28d,3ff4519c-6dc0-2a9f-1e19-249f92ace076)',
    '(state_providers_registered,b41e740b-372c-cbf5-c89e-121fc30ae222,e5256de7-28e9-0079-dd6d-c410fb648f41,47f62787-773b-c098-9df3-4a9bae4b65c0,3b033100-aacc-10b4-16f9-1dcf27656',
    '(triggers,68b875fc-1585-3fbd-9356-621f6fcb6f2d,407c0130-fb27-1258-6e00-b5356a4e37e9,d07c39bb-6037-3ad3-981e-d8307199a726,39645c85-ddd1-fddd-3679-f8e8d91c55d3)',
    '(indexes_constraints,b5974999-12c1-725d-cfb8-1245cc07f776,268767ad-fac4-8a79-1fc5-866f31f10780,50e7a3da-5999-2fb3-865b-61d701d67bc1,7ff09584-f530-c98d-1e12-bffd6f4c907b)',
    '(custom_json_type_index_requests,2cc46cea-2980-68e2-424a-a8bfaffddf73,620c0408-7151-255f-754f-e8a35242d406,6d0a125c-c8ff-24a0-2f15-a6cad865a38c,3d4c9a4a-b4f9-7569-8934-fe713b7c5359)',
    '(hived_connections,20fd6a8a-592b-e76d-eb93-15b4c57de3c2,5439bb50-0630-305a-034f-87c9326a6ded,f07addc5-dce8-5bb5-1b79-9ec821cc279b,09c1aed4-677c-d4eb-a405-35e973f89188)',
    '(deps_saved_ddl,ea91c6c0-eb6a-b473-eb1c-e426eadb1d09,549ba4bd-64d6-c554-11f4-d27e4b37b6e6,d3176a21-5841-14c3-0d52-6566cf12299e,cc8a1233-564b-27fd-3ffd-ce376cd366f7)',
    '(registered_tables,01d11432-b7d9-fb8e-a345-2e412e782cfd,ff824909-7631-1102-16f9-5b6ba2f88b74,07ad4206-ab16-75cc-4aaa-18ed4006d4f6,fe6f193c-4d9c-266a-3f43-0a67d8a6dcfb)',
    '(events_queue,47c432ad-9eab-ba67-7956-1c14fa210dec,0a710f7b-0af2-9ec6-b1eb-37e181e01473,a5e6d444-fbcd-9518-618b-cc3479932005,48a3b028-2a9e-c01e-0615-0737d43b7b81)',
    '(state_providers_registered,b41e740b-372c-cbf5-c89e-121fc30ae222,e5256de7-28e9-0079-dd6d-c410fb648f41,47f62787-773b-c098-9df3-4a9bae4b65c0,3b033100-aacc-10b4-16f9-1dcf276565ff)'
  ])
LOOP
    RAISE NOTICE 'new schema hash: %', _row;
END LOOP;
ASSERT NOT FOUND, 'Schema has changed, update hashes';
END;
$BODY$
;
