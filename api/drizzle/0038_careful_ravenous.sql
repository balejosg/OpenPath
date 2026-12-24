CREATE TABLE "removed_machine_tokens" (
	"token_hash" varchar(64) PRIMARY KEY NOT NULL,
	"removed_at" timestamp with time zone DEFAULT now() NOT NULL
);
