module Main exposing (main)

import Browser
import Draft
import Html exposing (..)
import Html.Attributes exposing (class, colspan, disabled)
import Html.Events exposing (onClick)
import Http
import Json.Decode as D
import Json.Encode as E


type alias Invoice =
    { id : String, customer : String, status : String, cents : Int }


type alias Page =
    { rows : List Invoice, next : Maybe String }


type alias Model =
    { history : List String, page : Page, busy : Bool, failed : Bool, form : Maybe Draft.Model, seed : String, serial : Int, note : String }


type Msg
    = Open
    | Form Draft.Msg
    | Load (List String)
    | Received (List String) (Result Http.Error Page)


decodePage : D.Decoder Page
decodePage =
    let
        invoice =
            D.map4 Invoice
                (D.field "invoice_id" D.string)
                (D.field "customer_id" D.string)
                (D.field "status" D.string)
                (D.field "total_cents" D.int)
    in
    D.map2 Page
        (D.at [ "data", "items" ] (D.list invoice))
        (D.maybe (D.field "next_cursor" D.string))


update : Msg -> Model -> ( Model, Cmd Msg )
update msg model =
    case msg of
        Open ->
            ( { model | form = Just (Draft.init (model.seed ++ String.fromInt model.serial)), note = "", serial = model.serial + 1 }, Cmd.none )

        Form Draft.Cancel ->
            ( { model | form = Nothing }, Cmd.none )

        Form event ->
            case model.form of
                Nothing ->
                    ( model, Cmd.none )

                Just draft ->
                    let
                        ( state, cmd, created ) =
                            Draft.update (model.seed ++ String.fromInt model.serial) event draft

                        advanced =
                            { model | serial = model.serial + 1 }
                    in
                    case created of
                        Just id ->
                            update (Load []) { advanced | form = Nothing, note = "Draft saved · " ++ id }

                        Nothing ->
                            ( { advanced | form = Just state }, Cmd.map Form cmd )

        Load history ->
            let
                fields =
                    case history of
                        cursor :: _ ->
                            [ ( "cursor", E.string cursor ) ]

                        [] ->
                            []
            in
            ( { model | busy = True, failed = False }
            , Http.post
                { url = "/op/invoice.list"
                , body = Http.jsonBody (E.object fields)
                , expect = Http.expectJson (Received history) decodePage
                }
            )

        Received history (Ok page) ->
            ( { model | history = history, page = page, busy = False, failed = False }, Cmd.none )

        Received _ (Err _) ->
            ( { model | failed = True, busy = False }, Cmd.none )


row : Invoice -> Html Msg
row invoice =
    tr []
        [ td [] [ text invoice.id ]
        , td [] [ text invoice.customer ]
        , td [] [ span [ class invoice.status ] [ text invoice.status ] ]
        , td [] [ text (if invoice.cents > 9007199254740991 then "Out of range" else String.fromInt invoice.cents) ]
        ]


view : Model -> Html Msg
view model =
    let
        action label target =
            button
                [ disabled (model.busy || model.form /= Nothing || target == Nothing)
                , onClick (Load (Maybe.withDefault [] target))
                ]
                [ text label ]

        status =
            if model.busy then
                "Loading"

            else if model.failed then
                "Refresh failed"

            else
                "Connected"

        rows =
            if List.isEmpty model.page.rows then
                [ tr [] [ td [ colspan 4 ] [ text (if model.failed then "Could not load invoices. Try Refresh." else if model.busy then "Loading…" else "No invoices yet.") ] ] ]

            else
                List.map row model.page.rows
    in
    div []
        [ header [] [ strong [] [ text "Ledger" ], span [ class status, Html.Attributes.attribute "role" "status" ] [ text status ] ]
        , main_ []
            [ section [] [ h1 [] [ text "Invoices" ], div []
                [ action "Refresh" (Just model.history)
                , if model.form == Nothing then
                    button [ class "primary", disabled model.busy, onClick Open ] [ text "+ New invoice" ]
                  else
                    text ""
                ] ]
            , case model.form of
                Just draft ->
                    Html.map Form (Draft.view Draft.Cancel draft)

                Nothing ->
                    if model.note == "" then text "" else p [ class "chosen" ] [ text model.note ]
            , table []
                [ thead [] [ tr [] (List.map (\title -> th [] [ text title ]) [ "Invoice", "Customer", "Status", "Total (cents)" ]) ]
                , tbody [] rows
                ]
            , nav []
                [ action "Previous" (List.tail model.history)
                , action "Next" (Maybe.map (\cursor -> cursor :: model.history) model.page.next)
                ]
            ]
        ]


main : Program String Model Msg
main =
    Browser.element
        { init = \seed -> update (Load []) (Model [] (Page [] Nothing) False False Nothing seed 0 "")
        , update = update
        , subscriptions = always Sub.none
        , view = view
        }
